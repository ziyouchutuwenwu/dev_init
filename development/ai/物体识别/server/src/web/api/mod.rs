pub mod alert;
pub mod detection;
pub mod health;
pub mod models;
pub mod objects;
pub mod streams;
pub mod teach;
pub mod webrtc;
pub mod zone;

pub use alert::{get_alert, post_alert};
pub use detection::{get_detection, post_detection};
pub use health::health_check;
pub use models::get_models;
pub use streams::{get_streams, post_streams};
pub use teach::{teach_add, teach_clear, teach_delete, teach_list, teach_reload, teach_set_config, teach_snapshot, teach_thumb};
pub use webrtc::{handle_offer, handle_offer_no_path, resolve_stream_id};
pub use zone::{get_zone, post_zone};
