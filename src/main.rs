use argh::FromArgs;
use hudsucker::{
    certificate_authority::RcgenAuthority,
    hyper::{header::HeaderValue, Request},
    rcgen::{
        date_time_ymd, BasicConstraints, CertificateParams, DnType, IsCa, Issuer, KeyPair,
        KeyUsagePurpose,
    },
    rustls::crypto::aws_lc_rs,
    Body, HttpContext, HttpHandler, Proxy, RequestOrResponse,
};
use std::net::SocketAddr;
use tokio::net::TcpListener;
use tracing::{debug, info, warn};

/// Run a TLS mitm proxy that modifies Range header to be http_chunk_size bytes.
#[derive(FromArgs)]
struct StartMitm {
    /// port to bind proxy to, or 0 to let the OS pick a free one
    #[argh(option, short = 'p', default = "8080")]
    port: u16,

    /// pem file for self-signed certificate authority certificate
    #[argh(option, short = 'c', default = "\"cert.pem\".to_string()")]
    cert_file: String,

    /// pem file for the certificate authority's unencrypted private key
    #[argh(option, short = 'k', default = "\"key.pem\".to_string()")]
    key_file: String,

    /// range header chunk
    #[argh(option, short = 'r', default = "10485760")]
    http_chunk_size: u64,

    /// file to write the bound port into once the proxy is listening; callers
    /// can watch for it instead of guessing when the port is up
    #[argh(option)]
    ready_file: Option<String>,

    /// block until this file exists, print nothing, and exit; lets a caller
    /// wait for a ready file without needing a sleep command
    #[argh(option)]
    await_file: Option<String>,

    /// how many seconds --await-file waits before giving up
    #[argh(option, default = "5")]
    await_timeout: u64,

    /// write a new CA certificate and private key to -c and -k, replacing any
    /// that exist, and exit; no openssl needed
    #[argh(switch)]
    generate_ca: bool,

    /// exit when the process with this pid exits; mpv passes its own pid so a
    /// crashed or killed mpv does not leave the proxy running forever
    #[argh(option)]
    parent_pid: Option<u32>,

    /// log level: error, warn, info, debug or trace. RUST_LOG overrides it.
    #[argh(option, default = "\"warn\".to_string()")]
    log_level: String,
}

/// Widen a byte range so it always covers `http_chunk_size` bytes from its
/// start. Range ends are inclusive, so that is `start + chunk - 1`.
///
/// Returns `None` when the header must be forwarded untouched. That covers
/// suffix ranges (`bytes=-500`), multi-range requests, and anything that is not
/// a `bytes=` range: rewriting those would either change which bytes the client
/// asked for or silently drop every range after the first.
fn widen_range(value: &HeaderValue, http_chunk_size: u64) -> Option<HeaderValue> {
    let spec = value.to_str().ok()?.strip_prefix("bytes=")?;
    if spec.contains(',') {
        return None;
    }
    if http_chunk_size == 0 {
        return None;
    }
    let start: u64 = spec.split_once('-')?.0.parse().ok()?;
    let end = start.saturating_add(http_chunk_size - 1);
    let newrange = format!("bytes={}-{}", start, end);
    HeaderValue::from_str(&newrange).ok()
}

#[derive(Clone)]
struct RangeWidener {
    http_chunk_size: u64,
}

impl HttpHandler for RangeWidener {
    async fn handle_request(
        &mut self,
        _ctx: &HttpContext,
        mut req: Request<Body>,
    ) -> RequestOrResponse {
        debug!(method = %req.method(), uri = %req.uri(), "request");
        if let Some(newrange) = req
            .headers()
            .get("Range")
            .and_then(|val| widen_range(val, self.http_chunk_size))
        {
            debug!(range = ?newrange, "widened range");
            req.headers_mut().insert("Range", newrange);
        }
        req.into()
    }
}

/// Publish the bound port for whoever launched us.
///
/// Written to a temporary name and renamed, because rename is atomic: a reader
/// polling for the file either does not see it or sees the whole port, never a
/// half-written one.
///
/// The line is the port on success, or `error: <reason>` when startup failed.
fn write_ready_file(path: &str, line: &str) -> std::io::Result<()> {
    let tmp = format!("{}.tmp", path);
    std::fs::write(&tmp, format!("{}\n", line))?;
    std::fs::rename(&tmp, path)
}

/// Wait for `path` to appear. Exists so callers with no portable sleep command
/// -- mpv's Lua on Windows, in particular -- can still block until the proxy is
/// listening.
fn await_file(path: &str, timeout_secs: u64) -> bool {
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(timeout_secs);
    while std::time::Instant::now() < deadline {
        if std::fs::metadata(path).is_ok() {
            return true;
        }
        std::thread::sleep(std::time::Duration::from_millis(25));
    }
    false
}

/// Generate a self-signed CA for the proxy to mint leaf certificates from.
///
/// ECDSA P-256, which every TLS stack mpv may be built with (OpenSSL, GnuTLS,
/// mbedTLS, Schannel) accepts. Valid until 2049 so the dates stay in UTCTime,
/// which old verifiers handle best.
fn generate_ca() -> Result<(String, String), hudsucker::rcgen::Error> {
    let key = KeyPair::generate()?;
    let mut params = CertificateParams::default();
    params
        .distinguished_name
        .push(DnType::CommonName, "http-ytproxy local CA");
    params.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
    params.key_usages = vec![
        KeyUsagePurpose::KeyCertSign,
        KeyUsagePurpose::CrlSign,
        KeyUsagePurpose::DigitalSignature,
    ];
    params.not_before = date_time_ymd(2024, 1, 1);
    params.not_after = date_time_ymd(2049, 12, 31);
    let cert = params.self_signed(&key)?;
    Ok((cert.pem(), key.serialize_pem()))
}

/// Write `contents` to `path`, readable by the owner only on Unix: it is the
/// CA's private key.
fn write_private(path: &str, contents: &str) -> std::io::Result<()> {
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create(true).truncate(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    std::io::Write::write_all(&mut options.open(path)?, contents.as_bytes())
}

/// Whether the process `pid` still exists.
///
/// Signal 0 delivers nothing and only checks the pid. EPERM means it exists but
/// belongs to someone else, which still counts as alive.
#[cfg(unix)]
fn process_alive(pid: u32) -> bool {
    let Ok(pid) = libc::pid_t::try_from(pid) else {
        return false;
    };
    // SAFETY: kill with signal 0 has no side effects.
    if unsafe { libc::kill(pid, 0) } == 0 {
        return true;
    }
    std::io::Error::last_os_error().raw_os_error() != Some(libc::ESRCH)
}

/// Block until the process `pid` exits.
///
/// Polls once a second. mpv cleans the proxy up itself on a normal quit, so this
/// only matters after a crash or a kill, where a second's delay is irrelevant.
#[cfg(unix)]
fn wait_for_exit(pid: u32) {
    while process_alive(pid) {
        std::thread::sleep(std::time::Duration::from_secs(1));
    }
}

/// Block until the process `pid` exits.
///
/// Waits on a process handle rather than polling the pid: the handle pins that
/// exact process, so a later process that reuses the pid cannot keep us alive.
#[cfg(windows)]
fn wait_for_exit(pid: u32) {
    use windows_sys::Win32::Foundation::{GetLastError, ERROR_INVALID_PARAMETER};
    use windows_sys::Win32::System::Threading::{
        OpenProcess, WaitForSingleObject, INFINITE, PROCESS_SYNCHRONIZE,
    };
    // SAFETY: plain Win32 calls; the handle is only used here and is released
    // when the process exits.
    unsafe {
        let handle = OpenProcess(PROCESS_SYNCHRONIZE, 0, pid);
        if handle.is_null() {
            if GetLastError() == ERROR_INVALID_PARAMETER {
                // No such process: the parent is already gone.
                return;
            }
            warn!(pid, "cannot watch the parent process; it will not stop us");
            loop {
                std::thread::park();
            }
        }
        WaitForSingleObject(handle, INFINITE);
    }
}

/// Exit once `pid` exits, removing the ready file on the way out so a crashed
/// mpv leaves nothing behind in its script directory.
fn watch_parent(pid: u32, ready_file: Option<String>) {
    std::thread::spawn(move || {
        wait_for_exit(pid);
        info!(pid, "parent exited, shutting down");
        if let Some(path) = ready_file {
            let _ = std::fs::remove_file(path);
        }
        std::process::exit(0);
    });
}

/// Load the CA and bind the listening socket: everything that can fail before
/// the proxy is ready to serve.
async fn setup(
    args: &StartMitm,
) -> Result<(RcgenAuthority, TcpListener), Box<dyn std::error::Error>> {
    let key_pem = std::fs::read_to_string(&args.key_file)
        .map_err(|e| format!("cannot read {}: {}", args.key_file, e))?;
    let cert_pem = std::fs::read_to_string(&args.cert_file)
        .map_err(|e| format!("cannot read {}: {}", args.cert_file, e))?;
    let key_pair =
        KeyPair::from_pem(&key_pem).map_err(|e| format!("bad key {}: {}", args.key_file, e))?;
    let issuer = Issuer::from_ca_cert_pem(&cert_pem, key_pair)
        .map_err(|e| format!("bad CA certificate {}: {}", args.cert_file, e))?;
    let ca = RcgenAuthority::new(issuer, 1_000, aws_lc_rs::default_provider());

    // Bind before starting the proxy so the port is already listening by the
    // time the ready file names it. Port 0 asks the OS for any free port, which
    // is why the caller learns the real one from that file.
    let listener = TcpListener::bind(SocketAddr::from(([127, 0, 0, 1], args.port)))
        .await
        .map_err(|e| format!("cannot listen on 127.0.0.1:{}: {}", args.port, e))?;
    Ok((ca, listener))
}

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args: StartMitm = argh::from_env();

    let filter = tracing_subscriber::EnvFilter::try_from_default_env()
        .unwrap_or_else(|_| tracing_subscriber::EnvFilter::new(&args.log_level));
    tracing_subscriber::fmt()
        .with_env_filter(filter)
        .with_writer(std::io::stderr)
        .init();

    if let Some(path) = &args.await_file {
        return if await_file(path, args.await_timeout) {
            Ok(())
        } else {
            Err(format!("{} did not appear within {}s", path, args.await_timeout).into())
        };
    }

    if args.generate_ca {
        let (cert_pem, key_pem) = generate_ca()?;
        // A key left over from an older pair would not match the new cert.
        let _ = std::fs::remove_file(&args.key_file);
        write_private(&args.key_file, &key_pem)?;
        std::fs::write(&args.cert_file, cert_pem)?;
        info!(cert = %args.cert_file, key = %args.key_file, "generated a new CA");
        return Ok(());
    }

    if let Some(pid) = args.parent_pid {
        watch_parent(pid, args.ready_file.clone());
    }

    let (ca, listener) = match setup(&args).await {
        Ok(v) => v,
        Err(e) => {
            // Tell whoever waits on the ready file right away, with the reason,
            // instead of leaving them to time out on a proxy that has quit.
            if let Some(path) = &args.ready_file {
                let _ = write_ready_file(path, &format!("error: {}", e));
            }
            return Err(e);
        }
    };
    let bound = listener.local_addr()?;
    info!(addr = %bound, chunk_size = args.http_chunk_size, "listening");

    if let Some(path) = &args.ready_file {
        if let Err(e) = write_ready_file(path, &bound.port().to_string()) {
            // Not fatal on its own, but whoever launched us is probably waiting
            // on this file and will now time out instead of hanging forever.
            warn!(path, error = %e, "could not write ready file");
        }
    }

    let proxy = Proxy::builder()
        .with_listener(listener)
        .with_ca(ca)
        .with_rustls_connector(aws_lc_rs::default_provider())
        .with_http_handler(RangeWidener {
            http_chunk_size: args.http_chunk_size,
        })
        .build()?;

    proxy.start().await?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    const CHUNK: u64 = 1024;

    fn widened(range: &str) -> Option<String> {
        widen_range(&HeaderValue::from_str(range).unwrap(), CHUNK)
            .map(|v| v.to_str().unwrap().to_string())
    }

    #[test]
    fn widens_a_closed_range_from_its_start() {
        assert_eq!(widened("bytes=500-1000").as_deref(), Some("bytes=500-1523"));
    }

    #[test]
    fn widens_an_open_ended_range() {
        assert_eq!(widened("bytes=0-").as_deref(), Some("bytes=0-1023"));
    }

    #[test]
    fn requests_exactly_one_chunk() {
        let v = widened("bytes=0-").unwrap();
        let end: u64 = v.rsplit('-').next().unwrap().parse().unwrap();
        assert_eq!(end + 1, CHUNK);
    }

    #[test]
    fn zero_chunk_leaves_ranges_alone() {
        let value = HeaderValue::from_static("bytes=0-");
        assert_eq!(widen_range(&value, 0), None);
    }

    #[test]
    fn generated_ca_loads_as_an_issuer() {
        let (cert_pem, key_pem) = generate_ca().unwrap();
        let key = KeyPair::from_pem(&key_pem).unwrap();
        Issuer::from_ca_cert_pem(&cert_pem, key).unwrap();
        assert!(cert_pem.starts_with("-----BEGIN CERTIFICATE-----"));
    }

    #[test]
    fn saturates_instead_of_overflowing() {
        let range = format!("bytes={}-", u64::MAX);
        let expected = format!("bytes={}-{}", u64::MAX, u64::MAX);
        assert_eq!(widened(&range).as_deref(), Some(expected.as_str()));
    }

    #[test]
    fn leaves_suffix_ranges_alone() {
        assert_eq!(widened("bytes=-500"), None);
    }

    #[test]
    fn leaves_multi_ranges_alone() {
        // Rewriting would keep only the first range and drop the rest.
        assert_eq!(widened("bytes=0-100,200-300"), None);
    }

    #[test]
    fn leaves_other_units_alone() {
        assert_eq!(widened("BYTES=0-100"), None);
        assert_eq!(widened("items=0-100"), None);
    }

    #[test]
    fn leaves_unparseable_ranges_alone() {
        assert_eq!(widened("bytes=abc-def"), None);
        assert_eq!(widened("bytes=0"), None);
        assert_eq!(widened("bytes="), None);
    }

    #[cfg(unix)]
    #[test]
    fn own_process_is_alive() {
        assert!(process_alive(std::process::id()));
    }

    #[cfg(unix)]
    #[test]
    fn reaped_child_is_not_alive() {
        let mut child = std::process::Command::new("true").spawn().unwrap();
        let pid = child.id();
        child.wait().unwrap();
        assert!(!process_alive(pid));
    }

    #[test]
    fn wait_for_exit_returns_once_the_process_is_gone() {
        let mut child = std::process::Command::new(if cfg!(windows) { "cmd" } else { "true" })
            .args(if cfg!(windows) { &["/C", "exit"][..] } else { &[][..] })
            .spawn()
            .unwrap();
        let pid = child.id();
        child.wait().unwrap();
        // Would hang forever if a dead parent were mistaken for a live one.
        wait_for_exit(pid);
    }

    #[test]
    fn leaves_non_ascii_values_alone() {
        let value = HeaderValue::from_bytes(b"bytes=0-\xff").unwrap();
        assert_eq!(widen_range(&value, CHUNK), None);
    }
}
