use axum::{
    extract::State,
    Json,
};
use serde_json::{json, Value};
use std::sync::Arc;
use crate::web_rtc::WebRtcServer;

pub async fn get_models(State(server): State<Arc<WebRtcServer>>) -> Json<Value> {
    let models = server.list_models();
    Json(json!({
        "status": "ok",
        "models": models,
        "groups": models
    }))
}
