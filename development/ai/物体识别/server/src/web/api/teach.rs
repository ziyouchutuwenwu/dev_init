use axum::{
    extract::{Path, State},
    http::StatusCode,
    Json,
};
use serde::Deserialize;
use serde_json::{json, Value};
use std::sync::Arc;
use crate::detector::ipc::detect_wrapper::TeachConfig;
use crate::web_rtc::WebRtcServer;

#[derive(Debug, Deserialize)]
pub struct TeachAddRequest {
    pub stream_id: Option<String>,
    pub channel_id: Option<u32>,
    pub label: String,
    #[serde(default)]
    pub box_coords: Option<[i32; 4]>,
    #[serde(default)]
    pub threshold: Option<f32>,
}

pub async fn teach_list(State(server): State<Arc<WebRtcServer>>) -> (StatusCode, Json<Value>) {
    match server.teach_list() {
        Ok(items) => (
            StatusCode::OK,
            Json(json!({ "status": "ok", "templates": items })),
        ),
        Err(e) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({ "status": "error", "message": e })),
        ),
    }
}

pub async fn teach_add(
    State(server): State<Arc<WebRtcServer>>,
    Json(req): Json<TeachAddRequest>,
) -> (StatusCode, Json<Value>) {
    let label = req.label.trim();
    if label.is_empty() {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({ "status": "error", "message": "label 不能为空" })),
        );
    }

    let [left, top, right, bottom] = req.box_coords.unwrap_or([0, 0, 0, 0]);
    match server.teach_add(
        req.stream_id.as_deref(),
        req.channel_id,
        left,
        top,
        right,
        bottom,
        req.threshold,
        label,
    ) {
        Ok(class_id) => (
            StatusCode::OK,
            Json(json!({ "status": "ok", "class_id": class_id, "label": label })),
        ),
        Err(e) => (
            StatusCode::BAD_REQUEST,
            Json(json!({ "status": "error", "message": e })),
        ),
    }
}

pub async fn teach_delete(
    State(server): State<Arc<WebRtcServer>>,
    Path(index): Path<u32>,
) -> (StatusCode, Json<Value>) {
    match server.teach_delete(index) {
        Ok(()) => (StatusCode::OK, Json(json!({ "status": "ok" }))),
        Err(e) => (
            StatusCode::BAD_REQUEST,
            Json(json!({ "status": "error", "message": e })),
        ),
    }
}

pub async fn teach_clear(State(server): State<Arc<WebRtcServer>>) -> (StatusCode, Json<Value>) {
    match server.teach_clear() {
        Ok(()) => (StatusCode::OK, Json(json!({ "status": "ok" }))),
        Err(e) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({ "status": "error", "message": e })),
        ),
    }
}

pub async fn teach_set_config(
    State(server): State<Arc<WebRtcServer>>,
    Json(cfg): Json<TeachConfig>,
) -> (StatusCode, Json<Value>) {
    match server.teach_set_config(&cfg) {
        Ok(()) => (StatusCode::OK, Json(json!({ "status": "ok" }))),
        Err(e) => (
            StatusCode::BAD_REQUEST,
            Json(json!({ "status": "error", "message": e })),
        ),
    }
}

pub async fn teach_reload(State(server): State<Arc<WebRtcServer>>) -> (StatusCode, Json<Value>) {
    match server.teach_reload() {
        Ok(()) => (StatusCode::OK, Json(json!({ "status": "ok" }))),
        Err(e) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({ "status": "error", "message": e })),
        ),
    }
}

pub async fn teach_snapshot(
    State(server): State<Arc<WebRtcServer>>,
    Path(stream_id): Path<String>,
) -> (StatusCode, Json<Value>) {
    match server.teach_snapshot(&stream_id) {
        Ok(mut val) => {
            if let Some(obj) = val.as_object_mut() {
                obj.insert("status".to_string(), json!("ok"));
                obj.insert("format".to_string(), json!("bmp"));
            }
            (StatusCode::OK, Json(val))
        }
        Err(e) => (
            StatusCode::BAD_REQUEST,
            Json(json!({ "status": "error", "message": e })),
        ),
    }
}

pub async fn teach_thumb(
    State(server): State<Arc<WebRtcServer>>,
    Path(index): Path<u32>,
) -> (StatusCode, Json<Value>) {
    match server.teach_get_thumb_b64(index) {
        Ok(b64) => (
            StatusCode::OK,
            Json(json!({ "status": "ok", "format": "bmp", "image_b64": b64 })),
        ),
        Err(e) => (
            StatusCode::NOT_FOUND,
            Json(json!({ "status": "error", "message": e })),
        ),
    }
}
