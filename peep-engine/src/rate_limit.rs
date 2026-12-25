use std::{
    collections::HashMap,
    sync::Mutex,
    time::{Duration, Instant},
};

const MAX_TRACKED_KEYS: usize = 10_000;

/// Fixed-window counters for the few endpoints worth brute-forcing.
#[derive(Default)]
pub struct RateLimiter {
    windows: Mutex<HashMap<String, (Instant, u32)>>,
}

impl RateLimiter {
    /// Records one hit and reports whether it is still within `limit`.
    pub fn allow(&self, key: &str, limit: u32, window: Duration) -> bool {
        let now = Instant::now();
        let mut windows = self
            .windows
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        if windows.len() >= MAX_TRACKED_KEYS {
            windows.retain(|_, (reset_at, _)| *reset_at > now);
        }
        let entry = windows.entry(key.to_string()).or_insert((now + window, 0));
        if entry.0 <= now {
            *entry = (now + window, 0);
        }
        entry.1 = entry.1.saturating_add(1);
        entry.1 <= limit
    }

    pub fn clear(&self, key: &str) {
        self.windows
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .remove(key);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn limits_each_key_and_recovers_after_the_window() {
        let limiter = RateLimiter::default();
        let window = Duration::from_millis(40);
        assert!(limiter.allow("a", 2, window));
        assert!(limiter.allow("a", 2, window));
        assert!(!limiter.allow("a", 2, window));
        assert!(limiter.allow("b", 2, window));
        std::thread::sleep(Duration::from_millis(60));
        assert!(limiter.allow("a", 2, window));
        limiter.clear("a");
        assert!(limiter.allow("a", 1, window));
    }
}
