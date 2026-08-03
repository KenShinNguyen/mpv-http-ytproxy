use argh::FromArgs;
use third_wheel::hyper::http::HeaderValue;
use third_wheel::hyper::service::Service;
use third_wheel::hyper::{Body, Request};
use third_wheel::*;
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

    /// pem file for private signing key for the certificate authority
    #[argh(option, short = 'k', default = "\"key.pem\".to_string()")]
    key_file: String,

    /// range header chunk
    #[argh(option, short = 'r', default = "10485760")]
    http_chunk_size: u64,

    /// file to write the bound port into once the proxy is listening; callers
    /// can watch for it instead of guessing when the port is up
    #[argh(option)]
    ready_file: Option<String>,

    /// log level: error, warn, info, debug or trace. RUST_LOG overrides it.
    #[argh(option, default = "\"warn\".to_string()")]
    log_level: String,
}

/// Publish the bound port for whoever launched us.
///
/// Written to a temporary name and renamed, because rename is atomic: a reader
/// polling for the file either does not see it or sees the whole port, never a
/// half-written one.
fn write_ready_file(path: &str, port: u16) -> std::io::Result<()> {
    let tmp = format!("{}.tmp", path);
    std::fs::write(&tmp, format!("{}\n", port))?;
    std::fs::rename(&tmp, path)
}


/// Widen a byte range so it always reaches `http_chunk_size` bytes past its
/// start.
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
    let start: u64 = spec.split_once('-')?.0.parse().ok()?;
    let newrange = format!("bytes={}-{}", start, start.saturating_add(http_chunk_size));
    HeaderValue::from_str(&newrange).ok()
}

fn mitm(mut req: Request<Body>, mut third_wheel: ThirdWheel, http_chunk_size: u64) -> <ThirdWheel as Service<Request<Body>>>::Future {
    debug!(method = %req.method(), uri = %req.uri(), "request");
    if let Some(newrange) = req
        .headers()
        .get("Range")
        .and_then(|val| widen_range(val, http_chunk_size))
    {
        debug!(range = ?newrange, "widened range");
        req.headers_mut().insert("Range", newrange);
    }
    third_wheel.call(req)
}

#[tokio::main]
async fn main() -> Result<(), Error> {
    let args: StartMitm = argh::from_env();

    let filter = tracing_subscriber::EnvFilter::try_from_default_env()
        .unwrap_or_else(|_| tracing_subscriber::EnvFilter::new(&args.log_level));
    tracing_subscriber::fmt()
        .with_env_filter(filter)
        .with_writer(std::io::stderr)
        .init();

    let ca = CertificateAuthority::load_from_pem_files_with_passphrase_on_key(
        &args.cert_file,
        &args.key_file,
        "third-wheel",
    )?;
    let http_chunk_size = args.http_chunk_size;
    let trivial_mitm = mitm_layer(move |req, tw| mitm(req, tw, http_chunk_size));
    let mitm_proxy = MitmProxy::builder(trivial_mitm, ca).build();

    // Port 0 asks the OS for any free port, which is why the caller learns the
    // real one from the ready file rather than assuming the one it passed in.
    let (bound, mitm_proxy_fut) =
        mitm_proxy.bind(format!("127.0.0.1:{}", args.port).parse().unwrap());
    info!(addr = %bound, chunk_size = http_chunk_size, "listening");

    if let Some(path) = &args.ready_file {
        if let Err(e) = write_ready_file(path, bound.port()) {
            // Not fatal on its own, but whoever launched us is probably waiting
            // on this file and will now time out instead of hanging forever.
            warn!(path, error = %e, "could not write ready file");
        }
    }

    mitm_proxy_fut.await.unwrap();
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
        assert_eq!(widened("bytes=500-1000").as_deref(), Some("bytes=500-1524"));
    }

    #[test]
    fn widens_an_open_ended_range() {
        assert_eq!(widened("bytes=0-").as_deref(), Some("bytes=0-1024"));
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

    #[test]
    fn leaves_non_ascii_values_alone() {
        let value = HeaderValue::from_bytes(b"bytes=0-\xff").unwrap();
        assert_eq!(widen_range(&value, CHUNK), None);
    }
}
