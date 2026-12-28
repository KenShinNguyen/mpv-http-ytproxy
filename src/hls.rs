//! One bounded lookahead window per mpv process. Learn signed URLs from a
//! completed media playlist, but wait for the player's first GET before doing
//! any speculative I/O. Never guess the next signature or follow redirects.
use futures_util::{future::BoxFuture, stream, StreamExt};
use http_body_util::{BodyExt, Empty, Full, Limited};
use hudsucker::{
    hyper::{body::Bytes, header, HeaderMap, Request, Response, Uri},
    rustls::{crypto::aws_lc_rs, ClientConfig},
    Body,
};
use hyper_rustls::{ConfigBuilderExt, HttpsConnectorBuilder};
use hyper_util::{
    client::legacy::Client,
    rt::{TokioExecutor, TokioTimer},
};
use std::{
    collections::HashMap,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use tokio::{sync::Semaphore, task::JoinHandle, time::timeout};

const PLAYLIST_LIMIT: usize = 2 * 1024 * 1024;
const SEGMENT_LIMIT: usize = 8 * 1024 * 1024;
const MAX_SEGMENTS: usize = 8192;
const TTL: Duration = Duration::from_secs(30);

fn youtube(uri: &Uri) -> bool {
    uri.scheme_str() == Some("https")
        && uri.port_u16().unwrap_or(443) == 443
        && uri.authority().is_some_and(|a| !a.as_str().contains('@'))
        && uri.host().is_some_and(|h| h.ends_with(".googlevideo.com"))
}

// CONNECT supplies an explicit :443 authority even when the signed URL in
// the playlist did not. Preserve the complete path and query byte for byte.
fn canonical(uri: &Uri) -> Option<Uri> {
    Uri::builder()
        .scheme("https")
        .authority(uri.host()?)
        .path_and_query(uri.path_and_query()?.clone())
        .build()
        .ok()
}

pub fn manifest(uri: &Uri) -> bool {
    youtube(uri) && (uri.path().starts_with("/api/manifest/hls") || uri.path().ends_with(".m3u8"))
}

pub fn media(uri: &Uri) -> bool {
    youtube(uri) && (uri.path() == "/videoplayback" || uri.path().starts_with("/videoplayback/"))
}

// Even a live or byte-range playlist must not inherit the DASH range rewrite.
pub fn fragment(uri: &Uri) -> bool {
    uri.path().contains("/sq/")
        || uri.path().contains("/playlist_type/")
        || uri
            .query()
            .is_some_and(|q| q.split('&').any(|s| s.starts_with("sq=")))
}

#[derive(Default)]
struct Playlist {
    urls: Vec<Uri>,
    index: HashMap<Uri, usize>,
}

impl Playlist {
    fn parse(bytes: &[u8]) -> Option<Self> {
        let text = std::str::from_utf8(bytes).ok()?;
        if text.len() > PLAYLIST_LIMIT
            || text.lines().next()? != "#EXTM3U"
            || !text.trim_end().ends_with("#EXT-X-ENDLIST")
        {
            return None;
        }
        let mut list = Self::default();
        let mut segment = false;
        for line in text.lines().map(str::trim) {
            if [
                "#EXT-X-KEY",
                "#EXT-X-BYTERANGE",
                "#EXT-X-STREAM-INF",
                "#EXT-X-PART",
                "#EXT-X-I-FRAMES-ONLY",
            ]
            .iter()
            .any(|tag| line.starts_with(tag))
            {
                return None;
            }
            if line.starts_with("#EXTINF:") {
                segment = true;
            } else if !line.is_empty() && !line.starts_with('#') {
                let url: Uri = line.parse().ok()?;
                if !media(&url) {
                    return None;
                }
                let url = canonical(&url)?;
                if !segment
                    || list.urls.len() >= MAX_SEGMENTS
                    || list.index.insert(url.clone(), list.urls.len()).is_some()
                {
                    return None;
                }
                list.urls.push(url);
                segment = false;
            }
        }
        (!segment && !list.urls.is_empty()).then_some(list)
    }
}

type Reply = Response<Body>;
#[derive(Debug, PartialEq)]
enum Failure {
    Transient,
    Bypass,
}
type Fetch =
    Arc<dyn Fn(Uri, HeaderMap) -> BoxFuture<'static, Result<Reply, Failure>> + Send + Sync>;

struct Job(JoinHandle<Option<Reply>>);
impl Drop for Job {
    fn drop(&mut self) {
        self.0.abort();
    }
}

#[derive(Default)]
struct Window {
    playlist: Playlist,
    jobs: HashMap<usize, Job>,
    headers: HeaderMap,
    last: Option<Instant>,
    previous: Option<usize>,
    lookahead: usize,
    fast: usize,
    hits: u64,
    requests: u64,
    retries: u64,
}

impl Window {
    // Demand wait includes the benefit of work already done, unlike raw
    // throughput. Add parallelism when the player waits, trim on fast hits.
    fn tune(&mut self, wait: Duration, hit: bool, ok: bool, cap: usize) {
        self.requests += 1;
        self.hits += u64::from(hit && ok);
        if !ok {
            self.lookahead = (self.lookahead / 2).max(1);
            self.fast = 0;
        } else if wait >= Duration::from_millis(300) {
            self.lookahead = (self.lookahead + 1).min(cap);
            self.fast = 0;
        } else if hit && wait < Duration::from_millis(80) {
            self.fast += 1;
            if self.fast >= 4 {
                self.lookahead = self.lookahead.saturating_sub(1).max(cap.min(2));
                self.fast = 0;
            }
        } else {
            self.fast = 0;
        }
    }
}

#[derive(Clone)]
pub struct Prefetch {
    window: Arc<Mutex<Window>>,
    depth: usize,
    permits: Arc<Semaphore>,
    fetch: Fetch,
}

pub type HttpsClient = Client<
    hyper_rustls::HttpsConnector<hyper_util::client::legacy::connect::HttpConnector>,
    Empty<Bytes>,
>;
pub fn https_client() -> Result<HttpsClient, hudsucker::rustls::Error> {
    let tls = ClientConfig::builder_with_provider(Arc::new(aws_lc_rs::default_provider()))
        .with_safe_default_protocol_versions()?
        .with_webpki_roots()
        .with_no_client_auth();
    let connector = HttpsConnectorBuilder::new()
        .with_tls_config(tls)
        .https_only()
        .enable_http1()
        .build();
    Ok(Client::builder(TokioExecutor::new())
        .pool_timer(TokioTimer::new())
        .pool_idle_timeout(Duration::from_secs(12))
        .pool_max_idle_per_host(5)
        .build::<_, Empty<Bytes>>(connector))
}

impl Prefetch {
    pub fn new(depth: usize) -> Result<Self, hudsucker::rustls::Error> {
        let client = https_client()?;
        let fetch: Fetch = Arc::new(move |url, headers| {
            let client = client.clone();
            Box::pin(async move {
                let mut req = Request::get(url)
                    .body(Empty::new())
                    .map_err(|_| Failure::Bypass)?;
                *req.headers_mut() = headers;
                let res = client.request(req).await.map_err(|_| Failure::Transient)?;
                if matches!(res.status().as_u16(), 408 | 500 | 502 | 503 | 504) {
                    return Err(Failure::Transient);
                }
                // Only replay complete, unencoded whole segments. Never cache
                // errors, redirects, credentials, partial or private side effects.
                if res.status() != 200
                    || res.headers().contains_key(header::SET_COOKIE)
                    || res.headers().contains_key(header::CONTENT_RANGE)
                    || res.headers().contains_key(header::CONTENT_ENCODING)
                    || res
                        .headers()
                        .get_all(header::CACHE_CONTROL)
                        .iter()
                        .any(|h| {
                            h.to_str()
                                .unwrap_or("")
                                .to_ascii_lowercase()
                                .contains("no-store")
                        })
                {
                    return Err(Failure::Bypass);
                }
                let (parts, body) = res.into_parts();
                let data = Limited::new(body, SEGMENT_LIMIT)
                    .collect()
                    .await
                    .map_err(|e| {
                        if e.is::<http_body_util::LengthLimitError>() {
                            Failure::Bypass
                        } else {
                            Failure::Transient
                        }
                    })?
                    .to_bytes();
                if data.is_empty() {
                    return Err(Failure::Bypass);
                }
                let mut out = Response::builder().header(header::CONTENT_LENGTH, data.len());
                if let Some(mime) = parts.headers.get(header::CONTENT_TYPE) {
                    out = out.header(header::CONTENT_TYPE, mime);
                }
                out.body(Body::from(Full::new(data)))
                    .map_err(|_| Failure::Bypass)
            })
        });
        let depth = depth.min(4);
        Ok(Self {
            depth,
            fetch,
            window: Default::default(),
            permits: Arc::new(Semaphore::new(depth + 1)),
        })
    }

    // Only numeric counters leave the process. No media URLs or headers.
    pub fn publish_stats(&self, path: String) {
        let window = self.window.clone();
        let permits = self.permits.clone();
        let depth = self.depth;
        tokio::spawn(async move {
            let mut last = String::new();
            loop {
                tokio::time::sleep(Duration::from_secs(1)).await;
                let line = {
                    let w = window.lock().unwrap();
                    if w.requests == 0 {
                        continue;
                    }
                    let busy = depth + 1 - permits.available_permits();
                    format!(
                        "{} {} {} {} {}",
                        w.hits, w.requests, busy, w.lookahead, w.retries
                    )
                };
                if line != last && crate::write_ready_file(&path, &line).is_ok() {
                    last = line;
                }
            }
        });
    }

    // Tee the response instead of delaying startup or consuming an oversized
    // playlist. The sentinel records a clean EOF, including chunked responses.
    pub fn observe(&self, res: Reply) -> Reply {
        if self.depth == 0
            || !(res.status() == 200 || res.status() == 206)
            || res.headers().contains_key(header::CONTENT_ENCODING)
        {
            return res;
        }
        // With Content-Length, hyper may stop polling on the final frame.
        let length = res
            .headers()
            .get(header::CONTENT_LENGTH)
            .and_then(|h| h.to_str().ok()?.parse::<usize>().ok());
        let window = self.window.clone();
        let initial = self.depth.min(3);
        let mut buf = Some(Vec::new());
        res.map(move |body| {
            let chunks = body
                .into_data_stream()
                .map(Some)
                .chain(stream::iter([None]))
                .filter_map(move |item| {
                    let complete = match (&item, &mut buf) {
                        (Some(Ok(chunk)), Some(data))
                            if data.len() + chunk.len() <= PLAYLIST_LIMIT =>
                        {
                            data.extend_from_slice(chunk);
                            length == Some(data.len())
                        }
                        (None, Some(_)) => length.is_none(),
                        _ => {
                            buf = None;
                            false
                        }
                    };
                    if complete {
                        if let Some(playlist) = buf.take().and_then(|b| Playlist::parse(&b)) {
                            tracing::info!(segments = playlist.urls.len(), "HLS VOD playlist");
                            *window.lock().unwrap() = Window {
                                playlist,
                                lookahead: initial,
                                ..Default::default()
                            };
                        }
                    }
                    std::future::ready(item)
                });
            Body::from_stream(chunks)
        })
    }

    fn spawn(&self, url: Uri, headers: HeaderMap) -> Job {
        let fetch = self.fetch.clone();
        let permits = self.permits.clone();
        let window = Arc::downgrade(&self.window);
        Job(tokio::spawn(async move {
            let _permit = permits.acquire().await.ok()?;
            match timeout(
                Duration::from_millis(2500),
                fetch(url.clone(), headers.clone()),
            )
            .await
            {
                Ok(Ok(reply)) => return Some(reply),
                Ok(Err(Failure::Bypass)) => return None,
                _ => {}
            }
            tokio::time::sleep(Duration::from_millis(150)).await;
            window.upgrade()?.lock().unwrap().retries += 1;
            timeout(Duration::from_secs(3), fetch(url, headers))
                .await
                .ok()?
                .ok()
        }))
    }

    pub fn known(&self, uri: &Uri) -> bool {
        canonical(uri).is_some_and(|u| self.window.lock().unwrap().playlist.index.contains_key(&u))
    }

    pub async fn segment(&self, req: &Request<Body>) -> Option<Reply> {
        let start = Instant::now();
        let (mut job, hit, index) = {
            let mut w = self.window.lock().unwrap();
            let &i = w.playlist.index.get(&canonical(req.uri())?)?;
            let h = req.headers();
            if req.method() != "GET"
                || h.get(header::RANGE).is_some_and(|r| r != "bytes=0-")
                || [
                    header::AUTHORIZATION,
                    header::COOKIE,
                    header::IF_RANGE,
                    header::IF_NONE_MATCH,
                    header::IF_MODIFIED_SINCE,
                    header::IF_MATCH,
                    header::IF_UNMODIFIED_SINCE,
                ]
                .iter()
                .any(|key| h.contains_key(key))
            {
                return None;
            }
            // No cookies, tokens or arbitrary headers copied to another host.
            let mut headers = HeaderMap::new();
            for key in [header::USER_AGENT, header::ACCEPT, header::ACCEPT_LANGUAGE] {
                if let Some(v) = h.get(&key) {
                    headers.insert(key, v.clone());
                }
            }
            if w.headers != headers || w.last.is_some_and(|t| t.elapsed() > TTL) {
                w.jobs.clear();
                w.headers = headers.clone();
            }
            if w.previous.is_some_and(|prev| prev + 1 != i) {
                // Seek: keep overlapping work, stop speculating far ahead.
                w.lookahead = 1;
                w.fast = 0;
            }
            w.previous = Some(i);
            w.last = Some(Instant::now());
            let ready = w.jobs.remove(&i);
            let hit = ready.is_some();
            let job =
                ready.unwrap_or_else(|| self.spawn(w.playlist.urls[i].clone(), headers.clone()));
            let end = (i + 1 + w.lookahead).min(w.playlist.urls.len());
            w.jobs.retain(|&n, _| n > i && n < end);
            for n in i + 1..end {
                let url = w.playlist.urls[n].clone();
                w.jobs
                    .entry(n)
                    .or_insert_with(|| self.spawn(url, headers.clone()));
            }
            (job, hit, i)
        };
        // If the speculative request failed or stalled, retry once through
        // hudsucker with mpv's original headers, including its exact Range.
        let reply = timeout(Duration::from_secs(4), &mut job.0)
            .await
            .ok()
            .and_then(Result::ok)
            .flatten();
        let mut w = self.window.lock().unwrap();
        if w.previous == Some(index) && w.playlist.urls.get(index) == canonical(req.uri()).as_ref()
        {
            w.tune(start.elapsed(), hit, reply.is_some(), self.depth);
        }
        tracing::info!(
            hit,
            depth = w.lookahead,
            success = reply.is_some(),
            "HLS segment"
        );
        reply
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::RangeWidener;
    use hudsucker::RequestOrResponse;
    use std::sync::atomic::{AtomicUsize, Ordering};

    fn url(n: usize) -> String {
        format!("https://rr1.googlevideo.com/videoplayback/itag/616/sq/{n}?sig=a%2Fb")
    }

    fn vod() -> String {
        let mut data = String::from("#EXTM3U\n#EXT-X-TARGETDURATION:5\n");
        for i in 0..8 {
            data.push_str(&format!("#EXTINF:5,\n{}\n", url(i)));
        }
        data + "#EXT-X-ENDLIST\n"
    }

    #[test]
    fn only_complete_youtube_vod() {
        let text = vod();
        assert_eq!(Playlist::parse(text.as_bytes()).unwrap().urls.len(), 8);
        for bad in [
            text.replace("#EXT-X-ENDLIST", ""),
            text.replace("#EXTINF:", "#EXT-X-BYTERANGE:1024\n#EXTINF:"),
            text.replace("#EXTINF:", "#EXT-X-KEY:METHOD=AES-128\n#EXTINF:"),
            text.replace("rr1.googlevideo.com", "127.0.0.1"),
            text.replace("rr1.googlevideo.com", "rr1.googlevideo.com.invalid"),
            text.replace("rr1.googlevideo.com", "evil@rr1.googlevideo.com"),
            text.replace("https:", "http:"),
            text.replace("rr1.googlevideo.com", "rr1.googlevideo.com:9999"),
            text.replace(&url(1), &url(0)),
        ] {
            assert!(Playlist::parse(bad.as_bytes()).is_none());
        }
    }

    fn request(n: usize) -> Request<Body> {
        Request::get(url(n).replace(".com/", ".com:443/"))
            .header("range", "bytes=0-")
            .body(Body::empty())
            .unwrap()
    }

    async fn setup(depth: usize) -> RangeWidener {
        let hls = Prefetch::new(depth).unwrap();
        let res = hls.observe(Response::new(Body::from(vod())));
        assert_eq!(res.into_body().collect().await.unwrap().to_bytes(), vod());
        RangeWidener {
            dash: None,
            adaptive: None,
            client: https_client().unwrap(),
            hls,
            manifest: false,
            http_chunk_size: 1024,
        }
    }

    #[tokio::test]
    async fn adaptive_only_rewrites_eligible_dash() {
        let mut proxy = setup(0).await;
        proxy.http_chunk_size = 10 << 20;
        proxy.adaptive = Some(crate::adaptive::Controller::new(10 << 20));
        for (url, expected) in [
            (
                "https://rr1.googlevideo.com/videoplayback?itag=137",
                "bytes=0-2097151",
            ),
            ("https://rr1.googlevideo.com/videoplayback?sq=7", "bytes=0-"),
            ("https://example.com/videoplayback", "bytes=0-10485759"),
        ] {
            let req = Request::get(url)
                .header("range", "bytes=0-")
                .body(Body::empty())
                .unwrap();
            let RequestOrResponse::Request(sent) = proxy.route(req).await else {
                panic!()
            };
            assert_eq!(sent.headers()["range"], expected);
        }
    }

    #[tokio::test]
    async fn fixed_length_playlist_registered_before_eof() {
        let hls = Prefetch::new(2).unwrap();
        let res = Response::builder()
            .header("content-length", vod().len())
            .body(Body::from(vod()))
            .unwrap();
        let mut body = hls.observe(res).into_body();
        assert!(body.frame().await.unwrap().is_ok());
        assert!(hls.known(request(0).uri()));
        assert!(!hls.known(&url(0).replace("a%2Fb", "changed").parse().unwrap()));
    }

    #[tokio::test]
    async fn parallel_window_reuses_downloads_and_replaces_them_on_seek() {
        let mut proxy = setup(3).await;
        let count = Arc::new(AtomicUsize::new(0));
        let started = count.clone();
        // First four deliveries must overlap; a sequential implementation times out.
        let barrier = Arc::new(tokio::sync::Barrier::new(4));
        proxy.hls.fetch = Arc::new(move |uri, headers| {
            assert!(headers.is_empty());
            let gate = barrier.clone();
            let n = started.fetch_add(1, Ordering::SeqCst);
            Box::pin(async move {
                if n < 4 {
                    gate.wait().await;
                }
                Ok(Response::new(Body::from(uri.to_string())))
            })
        });
        for i in [0, 1, 7] {
            let RequestOrResponse::Response(res) = proxy.route(request(i)).await else {
                panic!("cache miss")
            };
            assert_eq!(res.into_body().collect().await.unwrap().to_bytes(), url(i));
            let w = proxy.hls.window.lock().unwrap();
            assert_eq!(w.jobs.len(), if i == 7 { 0 } else { 3 });
        }
        assert!(count.load(Ordering::SeqCst) <= 6);
    }

    #[tokio::test]
    async fn failed_segment_retries_original_request_and_dash_still_widens() {
        let mut proxy = setup(3).await;
        proxy.hls.fetch = Arc::new(|_, _| Box::pin(async { Err(Failure::Bypass) }));
        let RequestOrResponse::Request(req) = proxy.route(request(0)).await else {
            panic!()
        };
        assert_eq!(req.headers()["range"], "bytes=0-");
        assert_eq!(req.uri(), request(0).uri());
        let mut dash = request(1);
        *dash.uri_mut() = "https://rr1.googlevideo.com/videoplayback?itag=251"
            .parse()
            .unwrap();
        let RequestOrResponse::Request(req) = proxy.route(dash).await else {
            panic!()
        };
        assert_eq!(req.headers()["range"], "bytes=0-1023");
    }

    #[tokio::test]
    async fn bypass_disabled_sensitive_and_partial_requests() {
        let mut proxy = setup(4).await;
        proxy.hls.fetch = Arc::new(|_, _| panic!("unexpected fetch"));
        for (key, value) in [
            ("range", "bytes=4-7"),
            ("cookie", "x"),
            ("authorization", "test"),
        ] {
            let mut req = request(1);
            req.headers_mut().insert(key, value.parse().unwrap());
            let RequestOrResponse::Request(out) = proxy.route(req).await else {
                panic!()
            };
            assert_eq!(out.headers()[key], value);
        }
        assert!(proxy.hls.window.lock().unwrap().jobs.is_empty());
        let disabled = setup(0).await;
        assert!(!disabled.hls.known(request(0).uri()));
    }
    #[test]
    fn adaptation_has_bounds_and_hysteresis() {
        let mut w = Window {
            lookahead: 3,
            ..Default::default()
        };
        for _ in 0..4 {
            w.tune(Duration::from_millis(20), true, true, 4);
        }
        assert_eq!(w.lookahead, 2);
        for _ in 0..5 {
            w.tune(Duration::from_millis(500), true, true, 4);
        }
        assert_eq!(w.lookahead, 4);
        w.tune(Duration::ZERO, false, false, 4);
        assert_eq!((w.lookahead, w.hits, w.requests), (2, 9, 10));
    }

    #[tokio::test]
    async fn transient_failure_retries_and_seek_limits_work() {
        let mut proxy = setup(4).await;
        let first = Arc::new(AtomicUsize::new(0));
        proxy.hls.fetch = Arc::new(move |uri, _| {
            let fail = uri == url(0).as_str() && first.fetch_add(1, Ordering::SeqCst) == 0;
            Box::pin(async move {
                if fail {
                    Err(Failure::Transient)
                } else {
                    Ok(Response::new(Body::from("ok")))
                }
            })
        });
        assert!(matches!(
            proxy.route(request(0)).await,
            RequestOrResponse::Response(_)
        ));
        assert!(matches!(
            proxy.route(request(5)).await,
            RequestOrResponse::Response(_)
        ));
        let w = proxy.hls.window.lock().unwrap();
        assert_eq!((w.retries, w.requests, w.jobs.len()), (1, 2, 1));
        assert!(w.jobs.contains_key(&6));
    }
}
