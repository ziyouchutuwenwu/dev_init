use crate::detector::detection_result::DetectionResult;
use std::sync::Arc;
use tokio::sync::{broadcast, RwLock};

pub struct WebRtcHandler;

impl WebRtcHandler {
    pub fn start(
        stream_id: impl Into<String>,
        receiver: broadcast::Receiver<Arc<DetectionResult>>,
        tx_broadcast: broadcast::Sender<String>,
        latest_detection: Arc<RwLock<Option<String>>>,
    ) {
        tokio::spawn(loop_check(
            stream_id.into(),
            receiver,
            tx_broadcast,
            latest_detection,
        ));
    }
}

fn class_matches_filter(target_classes: &[String], label: Option<&str>, class_id: Option<i32>) -> bool {
    if target_classes.is_empty() {
        return true;
    }
    if let Some(lbl) = label {
        let lbl_norm = lbl.trim().to_ascii_lowercase().replace('_', "-");
        if target_classes.iter().any(|c| {
            let c_norm = c.trim().to_ascii_lowercase().replace('_', "-");
            c_norm == lbl_norm
        }) {
            return true;
        }
    }
    if let Some(cid) = class_id {
        let cid_str = cid.to_string();
        if target_classes.iter().any(|c| c.trim() == cid_str) {
            return true;
        }
    }
    false
}

async fn loop_check(
    stream_id: String,
    mut receiver: broadcast::Receiver<Arc<DetectionResult>>,
    tx_broadcast: broadcast::Sender<String>,
    latest_detection: Arc<RwLock<Option<String>>>,
) {
    loop {
        match receiver.recv().await {
            Ok(result) => {
                let mut filtered = (*result).clone();
                let target_classes = {
                    let fallback = crate::config::ZoneConfig::default();
                    let ctx = crate::on_detected::ObjectTrackHandler::get_or_create_context(&stream_id, fallback);
                    let cfg = ctx.config.read().await;
                    cfg.target_classes.clone()
                };

                if !target_classes.is_empty() {
                    filtered.detections.retain(|det| {
                        let label = det.get("label").and_then(|v| v.as_str());
                        let class_id = det
                            .get("class_id")
                            .and_then(|v| v.as_i64())
                            .map(|n| n as i32);
                        class_matches_filter(&target_classes, label, class_id)
                    });
                }

                if let Ok(json_msg) = serde_json::to_string(&filtered) {
                    {
                        let mut cache = latest_detection.write().await;
                        *cache = Some(json_msg.clone());
                    }
                    let _ = tx_broadcast.send(json_msg);
                }
            }
            Err(broadcast::error::RecvError::Lagged(skipped)) => {
                log::warn!("[on_detected:webrtc:{stream_id}] 消费过慢，丢弃了 {skipped} 帧检测结果");
            }
            Err(broadcast::error::RecvError::Closed) => {
                break;
            }
        }
    }
}
