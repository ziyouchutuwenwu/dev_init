use crate::detector::detection_result::DetectionResult;
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::broadcast;

static CURRENT_ALERT_URL: std::sync::RwLock<Option<String>> = std::sync::RwLock::new(None);
static CURRENT_ALERT_COOLDOWN_SEC: std::sync::RwLock<Option<u64>> = std::sync::RwLock::new(None);
static CURRENT_ALERT_TIMEOUT_SEC: std::sync::RwLock<Option<u64>> = std::sync::RwLock::new(None);

pub fn get_alert_url() -> String {
    if let Ok(guard) = CURRENT_ALERT_URL.read()
        && let Some(ref url) = *guard
    {
        return url.clone();
    }
    String::new()
}

pub fn set_alert_url(url: impl Into<String>) {
    let u = url.into().trim().to_string();
    if let Ok(mut guard) = CURRENT_ALERT_URL.write() {
        *guard = Some(u);
    }
}

pub fn get_alert_cooldown_sec() -> Option<u64> {
    if let Ok(guard) = CURRENT_ALERT_COOLDOWN_SEC.read() {
        return *guard;
    }
    None
}

pub fn set_alert_cooldown_sec(sec: Option<u64>) {
    if let Ok(mut guard) = CURRENT_ALERT_COOLDOWN_SEC.write() {
        *guard = sec;
    }
}

pub fn get_alert_timeout_sec() -> Option<u64> {
    if let Ok(guard) = CURRENT_ALERT_TIMEOUT_SEC.read() {
        return *guard;
    }
    None
}

pub fn set_alert_timeout_sec(sec: Option<u64>) {
    if let Ok(mut guard) = CURRENT_ALERT_TIMEOUT_SEC.write() {
        *guard = sec;
    }
}

pub struct HttpPostHandler;

pub type HttpHandler = HttpPostHandler;

impl HttpPostHandler {
    pub fn start(
        stream_id: impl Into<String>,
        receiver: broadcast::Receiver<Arc<DetectionResult>>,
    ) {
        let stream_id = stream_id.into();
        let target = get_alert_url();
        if target.is_empty() {
            log::info!("[http_post:{stream_id}] httpposthandler 已成功启动 (当前未配置告警目标)");
        } else {
            log::info!("[http_post:{stream_id}] httpposthandler 已成功启动，当前告警目标: {target}");
        }
        tokio::spawn(loop_check(stream_id, receiver));
    }
}

async fn loop_check(
    stream_id: String,
    mut receiver: broadcast::Receiver<Arc<DetectionResult>>,
) {
    let client = reqwest::Client::builder()
        .build()
        .unwrap_or_default();

    let mut rule_last_post_time: std::collections::HashMap<String, std::time::Instant> = std::collections::HashMap::new();
    let mut generic_last_post_time: Option<std::time::Instant> = None;

    loop {
        match receiver.recv().await {
            Ok(result) => {
                if let Some(ctx) = crate::on_detected::ObjectTrackHandler::get_context(&stream_id) {
                    let cfg = ctx.config.read().await;
                    if !cfg.enabled {
                        continue;
                    }
                }

                let triggered_detections: Vec<_> = result
                    .detections
                    .iter()
                    .filter(|d| {
                        let is_triggered = d.get("triggered")
                            .and_then(|v| v.as_bool())
                            .unwrap_or(false);
                        let in_roi = d.get("in_roi")
                            .and_then(|v| v.as_bool())
                            .unwrap_or(false);
                        let crossed = d.get("crossed")
                            .and_then(|v| v.as_bool())
                            .unwrap_or(false);
                        is_triggered && (in_roi || crossed)
                    })
                    .cloned()
                    .collect();

                if triggered_detections.is_empty() {
                    continue;
                }

                let target_url = get_alert_url();
                if target_url.trim().is_empty() {
                    continue;
                }

                let now = std::time::Instant::now();
                let mut allowed_detections = Vec::new();
                let mut keys_to_update = Vec::new();
                let mut generic_triggered = false;

                for d in triggered_detections {
                    let maybe_rule_id = d.get("rule_id")
                        .and_then(|v| v.as_str())
                        .map(|s| s.trim())
                        .filter(|s| !s.is_empty());

                    let maybe_label = d.get("label")
                        .and_then(|v| v.as_str())
                        .map(|s| s.trim())
                        .filter(|s| !s.is_empty());

                    let cooldown_sec = d.get("cooldown_sec").and_then(|v| v.as_u64());

                    if let Some(rule_id) = maybe_rule_id {
                        match cooldown_sec {
                            Some(sec) if sec > 0 => {
                                let cooldown = Duration::from_secs(sec);
                                if let Some(last_time) = rule_last_post_time.get(rule_id) {
                                    if last_time.elapsed() < cooldown {
                                        continue;
                                    }
                                }
                                keys_to_update.push(rule_id.to_string());
                                allowed_detections.push(d);
                            }
                            _ => {
                                // Rule with no cooldown_sec or 0: ALWAYS ALLOWED!
                                // Strictly do NOT fallback to global alert_cooldown_sec!
                                allowed_detections.push(d);
                            }
                        }
                    } else if let Some(sec) = cooldown_sec {
                        // Target class has an explicit cooldown configured!
                        let target_key = maybe_label.map(|l| format!("target:{}", l)).unwrap_or_else(|| "target:default".to_string());
                        if sec > 0 {
                            let cooldown = Duration::from_secs(sec);
                            if let Some(last_time) = rule_last_post_time.get(&target_key) {
                                if last_time.elapsed() < cooldown {
                                    continue;
                                }
                            }
                            keys_to_update.push(target_key);
                            allowed_detections.push(d);
                        } else {
                            // Explicitly set to 0 seconds (real-time alert):
                            // Strictly do NOT fallback to global alert_cooldown_sec!
                            allowed_detections.push(d);
                        }
                    } else {
                        // Generic target class detection without specific cooldown: check global alert cooldown
                        if let Some(global_cooldown_sec) = get_alert_cooldown_sec() {
                            if global_cooldown_sec > 0 {
                                let cooldown = Duration::from_secs(global_cooldown_sec);
                                if let Some(last_time) = generic_last_post_time {
                                    if last_time.elapsed() < cooldown {
                                        continue;
                                    }
                                }
                            }
                        }
                        generic_triggered = true;
                        allowed_detections.push(d);
                    }
                }

                if allowed_detections.is_empty() {
                    continue;
                }

                for key in keys_to_update {
                    rule_last_post_time.insert(key, now);
                }
                if generic_triggered {
                    generic_last_post_time = Some(now);
                }

                let model_id = allowed_detections
                    .iter()
                    .find_map(|d| {
                        d.get("model_id")
                            .and_then(|v| v.as_str())
                            .map(|s| s.trim())
                            .filter(|s| !s.is_empty())
                            .map(|s| s.to_string())
                    })
                    .or_else(|| crate::config::channel::load_config(&stream_id).model)
                    .unwrap_or_default();

                let formatted_detections: Vec<serde_json::Value> = allowed_detections
                    .iter()
                    .map(|d| {
                        let label = d.get("label").and_then(|v| v.as_str()).unwrap_or("target");
                        let confidence = d
                            .get("confidence")
                            .and_then(|v| v.as_f64())
                            .map(|c| (c * 100.0).round() / 100.0)
                            .unwrap_or(0.0);
                        let box_coord: Vec<i64> = d
                            .get("box")
                            .or_else(|| d.get("box_coord"))
                            .and_then(|v| v.as_array())
                            .map(|arr| {
                                arr.iter()
                                    .filter_map(|x| x.as_f64().map(|f| f.round() as i64))
                                    .collect()
                            })
                            .unwrap_or_default();

                        let mut item = serde_json::json!({
                            "label": label,
                            "confidence": confidence,
                            "box": box_coord,
                        });

                        if let Some(track_id) = d.get("track_id").and_then(|v| v.as_u64()) {
                            if let Some(item_obj) = item.as_object_mut() {
                                item_obj.insert("track_id".to_string(), serde_json::json!(track_id));
                            }
                        }

                        if let Some(rel_box) = d.get("rel_box").and_then(|v| v.as_array()).filter(|a| a.len() >= 4) {
                            let coords: Vec<f64> = rel_box
                                .iter()
                                .take(4)
                                .map(|x| x.as_f64().unwrap_or(0.0))
                                .collect();
                            let cx = ((coords[0] + coords[2]) / 2.0 * 10000.0).round() / 10000.0;
                            let cy = ((coords[1] + coords[3]) / 2.0 * 10000.0).round() / 10000.0;
                            if let Some(item_obj) = item.as_object_mut() {
                                item_obj.insert("rel_box".to_string(), serde_json::json!(coords));
                                item_obj.insert("center".to_string(), serde_json::json!([cx, cy]));
                            }
                        }

                        if let Some(in_roi) = d.get("in_roi").and_then(|v| v.as_bool()) {
                            if let Some(item_obj) = item.as_object_mut() {
                                item_obj.insert("in_roi".to_string(), serde_json::json!(in_roi));
                            }
                        }

                        if let Some(crossed) = d.get("crossed").and_then(|v| v.as_bool()) {
                            if let Some(item_obj) = item.as_object_mut() {
                                item_obj.insert("crossed".to_string(), serde_json::json!(crossed));
                            }
                        }

                        if let Some(alert_type) = d.get("alert_type").and_then(|v| v.as_str()) {
                            if !alert_type.is_empty() {
                                if let Some(item_obj) = item.as_object_mut() {
                                    item_obj.insert("alert_type".to_string(), serde_json::json!(alert_type));
                                }
                            }
                        }

                        if let Some(rule_id) = d.get("rule_id").and_then(|v| v.as_str()) {
                            if !rule_id.is_empty() {
                                if let Some(item_obj) = item.as_object_mut() {
                                    item_obj.insert("rule_id".to_string(), serde_json::json!(rule_id));
                                }
                            }
                        }

                        if let Some(rule_name) = d.get("rule_name").and_then(|v| v.as_str()) {
                            if !rule_name.is_empty() {
                                if let Some(item_obj) = item.as_object_mut() {
                                    item_obj.insert("rule_name".to_string(), serde_json::json!(rule_name));
                                }
                            }
                        }

                        if let Some(text) = d
                            .get("text")
                            .or_else(|| d.get("plate_text"))
                            .and_then(|v| v.as_str())
                        {
                            if !text.is_empty() {
                                if let Some(item_obj) = item.as_object_mut() {
                                    item_obj.insert("text".to_string(), serde_json::json!(text));
                                }
                            }
                        }

                        item
                    })
                    .collect();

                let payload = serde_json::json!({
                    "stream_id": stream_id,
                    "timestamp": result.timestamp,
                    "model_id": model_id,
                    "detections": formatted_detections,
                })
                .to_string();

                log::info!(
                    "[http_post:{stream_id}] 触发【{model_id}】告警 (目标数: {}) -> {target_url}\n{payload}",
                    formatted_detections.len()
                );

                let timeout_duration = get_alert_timeout_sec()
                    .map(Duration::from_secs)
                    .unwrap_or(Duration::from_secs(3));

                let client = client.clone();
                let stream_id_clone = stream_id.clone();
                let url_clone = target_url.clone();
                tokio::spawn(async move {
                    match client
                        .post(&url_clone)
                        .timeout(timeout_duration)
                        .header("Content-Type", "application/json")
                        .body(payload)
                        .send()
                        .await
                    {
                        Ok(resp) => {
                            if resp.status().is_success() {
                                log::info!("[http_post:{stream_id_clone}] 告警推送成功 (status={})", resp.status());
                            } else {
                                log::warn!("[http_post:{stream_id_clone}] 告警推送返回异常状态: {}", resp.status());
                            }
                        }
                        Err(e) => {
                            log::warn!("[http_post:{stream_id_clone}] 发送告警到 {url_clone} 失败: {e}");
                        }
                    }
                });
            }
            Err(broadcast::error::RecvError::Lagged(_)) => {}
            Err(broadcast::error::RecvError::Closed) => {
                break;
            }
        }
    }
}
