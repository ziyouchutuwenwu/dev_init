use std::collections::{HashMap, VecDeque};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

const MAX_PENDING_FRAMES: usize = 120;
const MIN_DELAY_MS: f64 = 0.0;
const MAX_DELAY_MS: f64 = 800.0;
const MAX_VALID_SAMPLE_MS: f64 = 1500.0;
const EMA_ALPHA: f64 = 0.2;

struct StreamDelayState {
    pending: VecDeque<(i64, Instant)>,
    pending_map: HashMap<i64, Instant>,
    ema_ms: f64,
    initialized: bool,
}

impl StreamDelayState {
    fn new() -> Self {
        Self {
            pending: VecDeque::with_capacity(MAX_PENDING_FRAMES),
            pending_map: HashMap::with_capacity(MAX_PENDING_FRAMES),
            ema_ms: 0.0,
            initialized: false,
        }
    }

    fn record_sent(&mut self, pts_ms: i64, now: Instant) {
        if pts_ms < 0 {
            return;
        }
        // 循环视频导致 pts 回绕时清理旧记录，防止误匹配
        if let Some((last_pts, _)) = self.pending.back() {
            if pts_ms + 2000 < *last_pts {
                self.pending.clear();
                self.pending_map.clear();
            }
        }
        if !self.pending_map.contains_key(&pts_ms) {
            self.pending.push_back((pts_ms, now));
        }
        self.pending_map.insert(pts_ms, now);

        while self.pending.len() > MAX_PENDING_FRAMES {
            if let Some((old_pts, _)) = self.pending.pop_front() {
                self.pending_map.remove(&old_pts);
            }
        }
    }

    fn record_ready(&mut self, pts_ms: i64, now: Instant) {
        if let Some(t0) = self.pending_map.remove(&pts_ms) {
            let sample_ms = now.saturating_duration_since(t0).as_secs_f64() * 1000.0;
            if sample_ms >= MIN_DELAY_MS && sample_ms <= MAX_VALID_SAMPLE_MS {
                if !self.initialized {
                    self.ema_ms = sample_ms.clamp(MIN_DELAY_MS, MAX_DELAY_MS);
                    self.initialized = true;
                } else {
                    let next = self.ema_ms * (1.0 - EMA_ALPHA) + sample_ms * EMA_ALPHA;
                    self.ema_ms = next.clamp(MIN_DELAY_MS, MAX_DELAY_MS);
                }
            }
        }
    }

    fn current(&self) -> Duration {
        if !self.initialized {
            Duration::from_millis(0)
        } else {
            Duration::from_millis(self.ema_ms.round() as u64)
        }
    }
}

fn registry() -> &'static Mutex<HashMap<String, StreamDelayState>> {
    static REG: OnceLock<Mutex<HashMap<String, StreamDelayState>>> = OnceLock::new();
    REG.get_or_init(|| Mutex::new(HashMap::new()))
}

/// 视频帧送入检测管道时调用，记录 `pts_ms -> 到达时刻`
pub fn record_frame_sent(stream_id: &str, pts_ms: i64) {
    if stream_id.is_empty() || pts_ms < 0 {
        return;
    }
    if let Ok(mut map) = registry().lock() {
        map.entry(stream_id.to_string())
            .or_insert_with(StreamDelayState::new)
            .record_sent(pts_ms, Instant::now());
    }
}

/// 拿到某帧检测结果时调用，按 `pts_ms` 计算真实推理延迟并做 EMA 平滑更新
pub fn record_detection_ready(stream_id: &str, pts_ms: i64) {
    if stream_id.is_empty() || pts_ms < 0 {
        return;
    }
    if let Ok(mut map) = registry().lock() {
        if let Some(st) = map.get_mut(stream_id) {
            st.record_ready(pts_ms, Instant::now());
        }
    }
}

/// 获取指定流当前的自适应视频对齐缓冲延迟（无需任何环境变量或手动配置）
pub fn current_delay(stream_id: &str) -> Duration {
    if stream_id.is_empty() {
        return Duration::from_millis(0);
    }
    registry()
        .lock()
        .ok()
        .and_then(|map| map.get(stream_id).map(|st| st.current()))
        .unwrap_or_else(|| Duration::from_millis(0))
}
