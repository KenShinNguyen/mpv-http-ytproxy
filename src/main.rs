use argh::FromArgs;
use third_wheel::hyper::{Request, Body};
use third_wheel::hyper::http::HeaderValue;
use third_wheel::hyper::service::Service;
use third_wheel::*;

/// Run a TLS mitm proxy that modifies Range header to be http_chunk_size bytes.
#[derive(FromArgs)]
struct StartMitm {
    /// port to bind proxy to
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
    //println!("req: {}", req.uri());
    if let Some(newrange) = req
        .headers()
        .get("Range")
        .and_then(|val| widen_range(val, http_chunk_size))
    {
        //println!("-> {:?}", newrange);
        req.headers_mut().insert("Range", newrange);
    }
    third_wheel.call(req)
}

#[tokio::main]
async fn main() -> Result<(), Error> {
    let args: StartMitm = argh::from_env();
    let ca = CertificateAuthority::load_from_pem_files_with_passphrase_on_key(
        &args.cert_file,
        &args.key_file,
        "third-wheel",
    )?;
    let trivial_mitm = mitm_layer(move |req, tw| mitm(req, tw, args.http_chunk_size));
    let mitm_proxy = MitmProxy::builder(trivial_mitm, ca).build();
    let (_, mitm_proxy_fut) = mitm_proxy.bind(format!("127.0.0.1:{}", args.port).parse().unwrap());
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
