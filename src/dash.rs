//! Resume only the missing tail of a Googlevideo partial response.
//! The downstream reader drives the stream, so seeks cancel pending retries.
use futures_util::{stream, StreamExt};
use http_body_util::{BodyExt, Empty};
use hudsucker::{
    hyper::{body::Bytes, header, HeaderMap, Request, Response, Uri},
    Body,
};
use std::{future::Future, io, time::Duration};

#[derive(Clone)]
pub struct Transfer {
    uri: Uri,
    headers: HeaderMap,
    start: u64,
    end: u64,
    sample: Option<crate::adaptive::Sample>,
}

fn bounds(res: &Response<Body>) -> Option<(u64, u64, u64)> {
    let h = res.headers();
    if res.status() != 206 || h.contains_key(header::CONTENT_ENCODING) {
        return None;
    }
    let (interval, total) = h
        .get(header::CONTENT_RANGE)?
        .to_str()
        .ok()?
        .strip_prefix("bytes ")?
        .split_once('/')?;
    let (first, last) = interval.split_once('-')?;
    let (first, last, total) = (
        first.parse::<u64>().ok()?,
        last.parse::<u64>().ok()?,
        total.parse::<u64>().ok()?,
    );
    let len = h
        .get(header::CONTENT_LENGTH)?
        .to_str()
        .ok()?
        .parse::<u64>()
        .ok()?;
    (first <= last && last < total && len == last - first + 1).then_some((first, last, total))
}

impl Transfer {
    pub fn capture(req: &Request<Body>) -> Option<Self> {
        if req.method() != "GET"
            || !crate::hls::media(req.uri())
            || req.uri().path() != "/videoplayback"
            || crate::hls::fragment(req.uri())
            || ["cookie", "authorization", "proxy-authorization", "if-range"]
                .iter()
                .any(|k| req.headers().contains_key(*k))
        {
            return None;
        }
        let (start, end) = req
            .headers()
            .get(header::RANGE)?
            .to_str()
            .ok()?
            .strip_prefix("bytes=")?
            .split_once('-')?;
        let mut headers = HeaderMap::new();
        for key in [
            "user-agent",
            "accept",
            "origin",
            "referer",
            "accept-language",
        ] {
            if let Some(v) = req.headers().get(key) {
                headers.insert(key, v.clone());
            }
        }
        Some(Self {
            uri: req.uri().clone(),
            headers,
            start: start.parse().ok()?,
            end: end.parse().ok()?,
            sample: None,
        })
    }

    pub fn adapt(&mut self, req: &mut Request<Body>, controller: &crate::adaptive::Controller) {
        let sample = controller.begin(&self.uri, self.start);
        self.end = self.start.saturating_add(sample.size.saturating_sub(1));
        let range = format!("bytes={}-{}", self.start, self.end);
        req.headers_mut()
            .insert(header::RANGE, range.parse().unwrap());
        self.sample = Some(sample);
    }

    pub fn repair<F, Fut>(self, res: Response<Body>, fetch: F) -> Response<Body>
    where
        F: Fn(Request<Empty<Bytes>>) -> Fut + Send + Sync + 'static,
        Fut: Future<Output = Option<Response<Body>>> + Send + Sync + 'static,
    {
        let Some((start, end, total)) = bounds(&res) else {
            return res;
        };
        if start != self.start || end > self.end {
            return res;
        }
        let tag = res.headers().get(header::ETAG).cloned();
        let state = (self, fetch, tag, start, 0u32);
        res.map(move |body| {
            Body::from_stream(stream::try_unfold(
                (body.into_data_stream(), state),
                move |(mut stream, (transfer, fetch, tag, mut pos, mut tries))| async move {
                    let failure =
                        || io::Error::new(io::ErrorKind::UnexpectedEof, "DASH range interrupted");
                    while pos <= end {
                        if let Some(Ok(bytes)) = stream.next().await {
                            if bytes.len() as u64 > end - pos + 1 {
                                return Err(failure());
                            }
                            pos += bytes.len() as u64;
                            if pos > end {
                                if let Some(sample) = &transfer.sample {
                                    sample.finish(pos - start, tries != 0);
                                }
                            }
                            return Ok(Some((bytes, (stream, (transfer, fetch, tag, pos, tries)))));
                        }
                        loop {
                            if tries >= 3 {
                                return Err(failure());
                            }
                            tries += 1;
                            tokio::time::sleep(Duration::from_millis(150 << (tries - 1))).await;
                            let mut req = Request::get(transfer.uri.clone())
                                .body(Empty::new())
                                .map_err(|_| failure())?;
                            *req.headers_mut() = transfer.headers.clone();
                            req.headers_mut().insert(
                                header::RANGE,
                                format!("bytes={pos}-{end}").parse().unwrap(),
                            );
                            if let Some(t) = &tag {
                                if !t.as_bytes().starts_with(b"W/") {
                                    req.headers_mut().insert(header::IF_RANGE, t.clone());
                                }
                            }
                            tracing::info!(attempt = tries, offset = pos, "DASH resume");
                            let Ok(Some(next)) =
                                tokio::time::timeout(Duration::from_secs(5), fetch(req)).await
                            else {
                                continue;
                            };
                            if matches!(next.status().as_u16(), 408 | 500 | 502 | 503 | 504) {
                                continue;
                            }
                            if bounds(&next) != Some((pos, end, total))
                                || tag
                                    .as_ref()
                                    .is_some_and(|t| next.headers().get(header::ETAG) != Some(t))
                            {
                                return Err(failure());
                            }
                            stream = next.into_body().into_data_stream();
                            break;
                        }
                    }
                    Ok(None)
                },
            ))
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{
        atomic::{AtomicUsize, Ordering},
        Arc,
    };
    fn request() -> Request<Body> {
        Request::get("https://rr1.googlevideo.com/videoplayback?itag=137&sig=a%2Fb")
            .header("range", "bytes=10-15")
            .body(Body::empty())
            .unwrap()
    }
    fn partial(start: u64, data: &'static str) -> Response<Body> {
        Response::builder()
            .status(206)
            .header("content-range", format!("bytes {start}-15/100"))
            .header("content-length", 16 - start)
            .body(Body::from(data))
            .unwrap()
    }
    #[tokio::test]
    async fn adaptive_sample_tracks_consumed_bytes() {
        let controller = crate::adaptive::Controller::new(10 << 20);
        let mut req = request();
        let mut transfer = Transfer::capture(&req).unwrap();
        transfer.adapt(&mut req, &controller);
        assert_eq!(req.headers()["range"], "bytes=10-2097161");
        let res = Response::builder()
            .status(206)
            .header("content-range", "bytes 10-2097161/10000000")
            .header("content-length", 2 << 20)
            .body(Body::from(vec![0u8; 2 << 20]))
            .unwrap();
        let result = transfer.repair(res, |_| async { None });
        assert_eq!(
            result.into_body().collect().await.unwrap().to_bytes().len(),
            2 << 20
        );
        assert_eq!(controller.begin(req.uri(), 2097162).size, 4 << 20);
    }

    #[tokio::test]
    async fn resume_multiple_truncations_without_duplicate_bytes() {
        let transfer = Transfer::capture(&request()).unwrap();
        let result = transfer.repair(partial(10, "ab"), |req| async move {
            assert_eq!(req.uri(), request().uri());
            Some(match req.headers()["range"].to_str().unwrap() {
                "bytes=12-15" => partial(12, "c"),
                "bytes=13-15" => partial(13, "def"),
                _ => panic!("wrong offset"),
            })
        });
        assert_eq!(
            result.into_body().collect().await.unwrap().to_bytes(),
            "abcdef"
        );
    }
    #[tokio::test]
    async fn wrong_offset_and_rate_limit_stop_immediately() {
        for status in [206, 429, 200] {
            let count = Arc::new(AtomicUsize::new(0));
            let calls = count.clone();
            let result =
                Transfer::capture(&request())
                    .unwrap()
                    .repair(partial(10, "a"), move |_| {
                        calls.fetch_add(1, Ordering::SeqCst);
                        async move {
                            let mut r = partial(10, "abcdef");
                            *r.status_mut() = status.try_into().unwrap();
                            Some(r)
                        }
                    });
            assert!(result.into_body().collect().await.is_err());
            assert_eq!(count.load(Ordering::SeqCst), 1);
        }
    }
    #[tokio::test]
    async fn retries_are_bounded() {
        let count = Arc::new(AtomicUsize::new(0));
        let calls = count.clone();
        let result = Transfer::capture(&request())
            .unwrap()
            .repair(partial(10, "a"), move |_| {
                calls.fetch_add(1, Ordering::SeqCst);
                async { None }
            });
        assert!(result.into_body().collect().await.is_err());
        assert_eq!(count.load(Ordering::SeqCst), 3);
    }
    #[test]
    fn bypass_credentials_and_fragments() {
        let mut req = request();
        req.headers_mut().insert("cookie", "x".parse().unwrap());
        assert!(Transfer::capture(&req).is_none());
        *req.uri_mut() = "https://rr1.googlevideo.com/videoplayback?sq=1"
            .parse()
            .unwrap();
        req.headers_mut().remove("cookie");
        assert!(Transfer::capture(&req).is_none());
    }
}
