//! 메모리 토큰 버킷. 단일 프로세스 홈서버 전제라 Redis 없이 충분하다.
//! 원본: org.whispersystems.textsecuregcm.limits.RateLimiters (Redis 기반)

use std::{collections::HashMap, sync::Mutex, time::Instant};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Bucket {
    Registration,
    AuthFailure,
    PrekeyFetch,
    Messages,
}

struct State {
    tokens: f64,
    last: Instant,
}

pub struct RateLimiter {
    map: Mutex<HashMap<(Bucket, String), State>>,
}

impl Default for RateLimiter {
    fn default() -> Self {
        Self {
            map: Mutex::new(HashMap::new()),
        }
    }
}

impl RateLimiter {
    /// per_minute 만큼 버스트 허용, 분당 per_minute 속도로 충전.
    /// 허용이면 Ok, 아니면 재시도까지 초.
    pub fn check(&self, bucket: Bucket, key: &str, per_minute: u32) -> Result<(), u64> {
        if per_minute == 0 {
            return Ok(()); // 0 = 제한 끔
        }
        let cap = per_minute as f64;
        let rate = cap / 60.0;
        let now = Instant::now();
        let Ok(mut map) = self.map.lock() else {
            return Ok(());
        };
        let st = map.entry((bucket, key.to_owned())).or_insert(State {
            tokens: cap,
            last: now,
        });
        st.tokens = (st.tokens + now.duration_since(st.last).as_secs_f64() * rate).min(cap);
        st.last = now;
        if st.tokens >= 1.0 {
            st.tokens -= 1.0;
            Ok(())
        } else {
            Err(((1.0 - st.tokens) / rate).ceil().max(1.0) as u64)
        }
    }

    /// 토큰을 소모하지 않고 고갈 여부만 확인 (인증 실패 차단용)
    pub fn is_exhausted(&self, bucket: Bucket, key: &str, per_minute: u32) -> bool {
        if per_minute == 0 {
            return false;
        }
        let Ok(map) = self.map.lock() else {
            return false;
        };
        map.get(&(bucket, key.to_owned())).is_some_and(|st| {
            let refill =
                Instant::now().duration_since(st.last).as_secs_f64() * per_minute as f64 / 60.0;
            st.tokens + refill < 1.0
        })
    }

    /// 가득 찬 버킷 정리 (메모리 누수 방지)
    pub fn sweep(&self, per_minute_of: impl Fn(Bucket) -> u32) {
        let now = Instant::now();
        if let Ok(mut map) = self.map.lock() {
            map.retain(|(b, _), st| {
                let cap = per_minute_of(*b) as f64;
                st.tokens + now.duration_since(st.last).as_secs_f64() * cap / 60.0 < cap
            });
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn burst_then_block() {
        let r = RateLimiter::default();
        for _ in 0..3 {
            assert!(r.check(Bucket::Registration, "ip", 3).is_ok());
        }
        assert!(r.check(Bucket::Registration, "ip", 3).is_err());
        assert!(r.check(Bucket::Registration, "other", 3).is_ok());
        assert!(r.is_exhausted(Bucket::Registration, "ip", 3));
    }
}
