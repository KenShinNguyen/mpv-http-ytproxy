//! A small per-proxy history shared by cloned HTTP handlers. Only hashes of
//! media URIs are retained. Audio, video and different videos train separately.
use hudsucker::hyper::Uri;
use std::{
    collections::{hash_map::DefaultHasher, VecDeque},
    hash::{Hash, Hasher},
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};

const MIB: u64 = 1024 * 1024;
const FIRST: u64 = 2 * MIB;

#[derive(Default)]
struct History {
    streams: VecDeque<Track>,
    sequence: u64,
}

struct Track {
    key: u64,
    sequence: u64,
    next: u64,
    size: u64,
}

#[derive(Clone)]
pub struct Controller {
    history: Arc<Mutex<History>>,
    limit: u64,
}

#[derive(Clone)]
pub struct Sample {
    controller: Controller,
    sequence: u64,
    started: Instant,
    pub size: u64,
}

impl Controller {
    pub fn new(limit: u64) -> Self {
        Self {
            history: Arc::default(),
            limit: limit.min(24 * MIB),
        }
    }

    pub fn begin(&self, uri: &Uri, start: u64) -> Sample {
        let mut hasher = DefaultHasher::new();
        uri.hash(&mut hasher);
        let key = hasher.finish();
        let mut state = self.history.lock().unwrap();
        let size = state
            .streams
            .iter()
            .position(|t| t.key == key)
            .and_then(|i| state.streams.remove(i))
            .filter(|t| t.next == start)
            .map_or(FIRST.min(self.limit), |t| t.size);
        state.sequence = state.sequence.wrapping_add(1);
        let sequence = state.sequence;
        state.streams.push_front(Track {
            key,
            sequence,
            next: start.saturating_add(size),
            size,
        });
        state.streams.truncate(8);
        Sample {
            controller: self.clone(),
            sequence,
            started: Instant::now(),
            size,
        }
    }
}

impl Sample {
    pub fn finish(&self, bytes: u64, retried: bool) {
        self.record(bytes, retried, self.started.elapsed());
    }

    fn record(&self, bytes: u64, retried: bool, elapsed: Duration) {
        // Exclude short tails. Delivery includes player backpressure, so this
        // measures consumption, not the full capacity of the network.
        if bytes != self.size || bytes == 0 {
            return;
        }
        let mut state = self.controller.history.lock().unwrap();
        let Some(track) = state
            .streams
            .iter_mut()
            .find(|t| t.sequence == self.sequence)
        else {
            return; // superseded by a seek or a newer request
        };
        let limit = self.controller.limit;
        // Target ~2 seconds per range, with a dead band to avoid oscillation.
        if retried || elapsed > Duration::from_secs(3) {
            track.size = (bytes / 2).max(MIB).min(limit);
        } else if elapsed < Duration::from_secs(1) {
            track.size = (2 * bytes).min(limit);
        }
        tracing::info!(
            bytes,
            elapsed_ms = elapsed.as_millis() as u64,
            retried,
            next_bytes = track.size,
            "DASH adaptive range"
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn growth_slowdown_retry_and_cap() {
        let controller = Controller::new(6 * MIB);
        let uri = Uri::from_static("https://video.test/a");
        let mut start = 0;
        for (expected, ms, retry) in [
            (2, 500, false),
            (4, 500, false),
            (6, 1600, false),
            (6, 4000, false),
            (3, 500, true),
        ] {
            let sample = controller.clone().begin(&uri, start);
            assert_eq!(sample.size, expected * MIB);
            sample.record(sample.size, retry, Duration::from_millis(ms));
            start += sample.size;
        }
        assert_eq!(controller.begin(&uri, start).size, 3 * MIB / 2);
    }

    #[test]
    fn separate_tracks_seek_and_stale_samples() {
        let c = Controller::new(u64::MAX);
        let a = Uri::from_static("https://video.test/a");
        let b = Uri::from_static("https://video.test/b");
        c.begin(&a, 0).finish(FIRST, false);
        let pending = c.begin(&a, FIRST);
        assert_eq!(pending.size, 4 * MIB);
        assert_eq!(c.begin(&b, FIRST).size, FIRST);
        assert_eq!(c.begin(&a, 99).size, FIRST);
        pending.finish(pending.size, false);
        assert_eq!(c.begin(&a, 99 + FIRST).size, FIRST);
        assert_eq!(Controller::new(4096).begin(&a, 0).size, 4096);
    }
}
