use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use super::ipc_connection::{
    IpcConnection, CMD_CREATE_CHANNEL, CMD_DETECT_LATEST, CMD_FEED_PACKET, CMD_FLUSH_CHANNEL,
    CMD_LIST_MODELS, CMD_RELEASE_ALL, CMD_RELEASE_CHANNEL, CMD_SET_CHANNEL_MODEL,
    CMD_TEACH_ADD, CMD_TEACH_CLEAR, CMD_TEACH_DELETE, CMD_TEACH_GET_THUMB, CMD_TEACH_LIST,
    CMD_TEACH_RELOAD, CMD_TEACH_SET_CONFIG, CMD_TEACH_SNAPSHOT, RESP_DETECT_RESULT, RESP_STATUS,
};

#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub struct TeachTemplateItem {
    pub index: usize,
    #[serde(default)]
    pub class_id: i32,
    pub label: String,
    #[serde(default)]
    pub threshold: f32,
    #[serde(default)]
    pub dim: usize,
}

#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub struct TeachConfig {
    #[serde(default = "default_true")]
    pub roi_enabled: bool,
    #[serde(default = "default_true")]
    pub auto_deskew: bool,
    #[serde(default)]
    pub bg_diff_thresh: u16,
    #[serde(default)]
    pub min_area: u32,
    #[serde(default)]
    pub sim_threshold: f32,
}

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub struct ModelItem {
    pub id: String,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub classes: Vec<String>,
}

#[derive(Debug, Clone, serde::Deserialize)]
#[serde(untagged)]
enum RawModelItem {
    Simple(String),
    Detailed {
        id: String,
        name: Option<String>,
        #[serde(default)]
        classes: Vec<String>,
    },
}

#[derive(Clone, Default)]
pub struct DetectWrapper {
    feed_clients: Arc<Mutex<HashMap<u32, Arc<Mutex<IpcConnection>>>>>,
    detect_clients: Arc<Mutex<HashMap<u32, Arc<Mutex<IpcConnection>>>>>,
    control_client: Arc<Mutex<Option<IpcConnection>>>,
    child_process: Arc<Mutex<Option<std::process::Child>>>,
    last_spawn_time: Arc<Mutex<Option<std::time::Instant>>>,
    spawn_mutex: Arc<Mutex<()>>,
    /// 已创建的通道状态: ch -> (codec, optional model_id)，用于 detector 崩溃重启后自动恢复
    channel_states: Arc<Mutex<HashMap<u32, (String, Option<String>)>>>,
    /// 最近一次下发的标定环境配置，用于 detector 崩溃重启后自动恢复
    last_teach_config: Arc<Mutex<Option<TeachConfig>>>,
}

impl DetectWrapper {
    pub fn new() -> Self {
        Self::default()
    }

    fn connect_or_restart(&self) -> Result<IpcConnection, String> {
        if let Ok(conn) = IpcConnection::connect() {
            return Ok(conn);
        }

        let _guard = self.spawn_mutex.lock().unwrap();
        // 双重检查，避免多线程同时重复拉起 detector
        if let Ok(conn) = IpcConnection::connect() {
            return Ok(conn);
        }

        // 回收已退出的子进程，防止僵尸进程堆积
        if let Ok(mut child_slot) = self.child_process.lock() {
            if let Some(child) = child_slot.as_mut() {
                if let Ok(Some(_)) = child.try_wait() {
                    *child_slot = None;
                }
            }
        }

        let should_spawn = {
            let last = self.last_spawn_time.lock().unwrap();
            match *last {
                Some(t) => t.elapsed() >= Duration::from_secs(3),
                None => true,
            }
        };

        let mut spawned_new = false;
        if should_spawn {
            let detector_bin = std::env::current_exe()
                .ok()
                .and_then(|p| p.parent().map(|d| d.join("detector")))
                .unwrap_or_else(|| std::path::PathBuf::from("./detector"));
            if detector_bin.exists() {
                log::warn!("[detector] 检测到 IPC 连接断开，正在尝试自动重启: {}", detector_bin.display());
                let mut cmd = std::process::Command::new(&detector_bin);
                if let Some(dir) = detector_bin.parent() {
                    if !dir.as_os_str().is_empty() {
                        cmd.current_dir(dir);
                    }
                }
                match cmd.stdin(std::process::Stdio::null()).spawn() {
                    Ok(child) => {
                        *self.child_process.lock().unwrap() = Some(child);
                        *self.last_spawn_time.lock().unwrap() = Some(std::time::Instant::now());
                        self.feed_clients.lock().unwrap().clear();
                        self.detect_clients.lock().unwrap().clear();
                        spawned_new = true;
                    }
                    Err(e) => {
                        log::error!("[detector] 自动拉起失败: {e}");
                    }
                }
            }
        }

        let start = std::time::Instant::now();
        let timeout = Duration::from_secs(8);
        let mut last_err = String::new();
        while start.elapsed() < timeout {
            match IpcConnection::connect() {
                Ok(mut conn) => {
                    if conn.ping().is_ok() {
                        log::info!("[detector] IPC 重连成功，算法服务已恢复");
                        if spawned_new {
                            self.replay_state_on_conn(&mut conn);
                        }
                        return Ok(conn);
                    }
                }
                Err(e) => {
                    last_err = e.to_string();
                }
            }
            std::thread::sleep(Duration::from_millis(120));
        }

        Err(format!(
            "连接算法守护进程 (@rk_detector_ipc) 超时: {last_err}"
        ))
    }

    fn encode_teach_config(cfg: &TeachConfig) -> Vec<u8> {
        let sim_x1000 = if cfg.sim_threshold > 0.0 && cfg.sim_threshold <= 1.0 {
            (cfg.sim_threshold * 1000.0).round() as u32
        } else {
            0
        };
        let mut payload = Vec::with_capacity(12);
        payload.push(if cfg.roi_enabled { 1 } else { 0 });
        payload.push(if cfg.auto_deskew { 1 } else { 0 });
        payload.extend_from_slice(&cfg.bg_diff_thresh.to_be_bytes());
        payload.extend_from_slice(&cfg.min_area.to_be_bytes());
        payload.extend_from_slice(&sim_x1000.to_be_bytes());
        payload
    }

    fn replay_state_on_conn(&self, conn: &mut IpcConnection) {
        let channels: Vec<(u32, String, Option<String>)> = {
            let map = self.channel_states.lock().unwrap();
            let mut list: Vec<_> = map
                .iter()
                .map(|(ch, (codec, model))| (*ch, codec.clone(), model.clone()))
                .collect();
            list.sort_by_key(|(ch, _, _)| *ch);
            list
        };
        let teach_cfg = self.last_teach_config.lock().unwrap().clone();

        if channels.is_empty() && teach_cfg.is_none() {
            return;
        }

        let mut restored = 0usize;
        for (ch, codec, model_opt) in channels {
            let mut payload = Vec::with_capacity(4 + codec.len());
            payload.extend_from_slice(&ch.to_be_bytes());
            payload.extend_from_slice(codec.as_bytes());
            if let Err(e) = conn.send_request(CMD_CREATE_CHANNEL, &payload) {
                log::warn!("[detector] 重放 CREATE_CHANNEL(ch={ch}) 发送失败: {e}");
                continue;
            }
            match conn.read_response() {
                Ok((RESP_STATUS, resp)) if resp.len() >= 4 => {
                    let st = i32::from_be_bytes([resp[0], resp[1], resp[2], resp[3]]);
                    if st < 0 {
                        log::warn!("[detector] 重放 CREATE_CHANNEL(ch={ch}, codec={codec}) 失败: {st}");
                        continue;
                    }
                    restored += 1;
                }
                Ok((cmd, _)) => {
                    log::warn!("[detector] 重放 CREATE_CHANNEL(ch={ch}) 响应异常: cmd={cmd:#x}");
                    continue;
                }
                Err(e) => {
                    log::warn!("[detector] 重放 CREATE_CHANNEL(ch={ch}) 接收失败: {e}");
                    continue;
                }
            }

            if let Some(model_id) = model_opt {
                if !model_id.is_empty() {
                    let mut mpayload = Vec::with_capacity(4 + model_id.len());
                    mpayload.extend_from_slice(&ch.to_be_bytes());
                    mpayload.extend_from_slice(model_id.as_bytes());
                    if conn.send_request(CMD_SET_CHANNEL_MODEL, &mpayload).is_ok() {
                        let _ = conn.read_response();
                    }
                }
            }
        }

        if let Some(cfg) = teach_cfg {
            let payload = Self::encode_teach_config(&cfg);
            if conn.send_request(CMD_TEACH_SET_CONFIG, &payload).is_ok() {
                let _ = conn.read_response();
            }
        }

        log::info!("[detector] 自动恢复完成：已重建 {restored} 个通道");
    }

    pub fn init_engine(&self) -> Result<(), String> {
        let conn = self.connect_or_restart()?;
        let mut ctrl = self.control_client.lock().unwrap();
        *ctrl = Some(conn);
        Ok(())
    }

    pub fn deinit_engine(&self) -> Result<(), String> {
        let mut ctrl = self.control_client.lock().unwrap();
        *ctrl = None;
        self.feed_clients.lock().unwrap().clear();
        self.detect_clients.lock().unwrap().clear();
        Ok(())
    }

    fn call_simple_cmd(&self, cmd: u8, ch: u32) -> Result<(), String> {
        let mut ctrl = self.control_client.lock().unwrap();
        let conn = match ctrl.as_mut() {
            Some(c) => c,
            None => {
                let new_conn = self.connect_or_restart()?;
                *ctrl = Some(new_conn);
                ctrl.as_mut().unwrap()
            }
        };

        let payload = ch.to_be_bytes();
        if let Err(e) = conn.send_request(cmd, &payload) {
            *ctrl = None;
            return Err(format!("ipc 发送命令失败: {e}"));
        }

        let (resp_cmd, resp_payload) = match conn.read_response() {
            Ok(r) => r,
            Err(e) => {
                *ctrl = None;
                return Err(format!("ipc 接收响应失败: {e}"));
            }
        };

        if resp_cmd != RESP_STATUS || resp_payload.len() < 4 {
            *ctrl = None;
            return Err(format!("ipc 响应错误: cmd={resp_cmd:#x}"));
        }

        let status = i32::from_be_bytes([
            resp_payload[0],
            resp_payload[1],
            resp_payload[2],
            resp_payload[3],
        ]);
        if status < 0 {
            return Err(format!("算法命令 ({cmd:#x}, ch={ch}) 执行失败: {status}"));
        }
        Ok(())
    }

    pub fn create_channel(&self, ch: u32) -> Result<(), String> {
        self.create_channel_with_codec(ch, "h264")
    }

    pub fn create_channel_with_codec(&self, ch: u32, codec: &str) -> Result<(), String> {
        self.feed_clients.lock().unwrap().remove(&ch);
        self.detect_clients.lock().unwrap().remove(&ch);
        let mut ctrl = self.control_client.lock().unwrap();
        let conn = match ctrl.as_mut() {
            Some(c) => c,
            None => {
                let new_conn = self.connect_or_restart()?;
                *ctrl = Some(new_conn);
                ctrl.as_mut().unwrap()
            }
        };

        let mut payload = Vec::with_capacity(4 + codec.len());
        payload.extend_from_slice(&ch.to_be_bytes());
        payload.extend_from_slice(codec.as_bytes());

        if let Err(e) = conn.send_request(CMD_CREATE_CHANNEL, &payload) {
            *ctrl = None;
            return Err(format!("ipc 发送命令失败: {e}"));
        }

        let (resp_cmd, resp_payload) = match conn.read_response() {
            Ok(r) => r,
            Err(e) => {
                *ctrl = None;
                return Err(format!("ipc 接收响应失败: {e}"));
            }
        };

        if resp_cmd != RESP_STATUS || resp_payload.len() < 4 {
            *ctrl = None;
            return Err(format!("ipc 响应错误: cmd={resp_cmd:#x}"));
        }

        let status = i32::from_be_bytes([
            resp_payload[0],
            resp_payload[1],
            resp_payload[2],
            resp_payload[3],
        ]);
        if status < 0 {
            return Err(format!("算法命令 (CREATE_CHANNEL, ch={ch}, codec={codec}) 执行失败: {status}"));
        }
        {
            let mut states = self.channel_states.lock().unwrap();
            let prev_model = states.get(&ch).and_then(|(_, m)| m.clone());
            states.insert(ch, (codec.to_string(), prev_model));
        }
        Ok(())
    }

    pub fn set_channel_model(&self, ch: u32, model_id: &str) -> Result<(), String> {
        let mut ctrl = self.control_client.lock().unwrap();
        let conn = match ctrl.as_mut() {
            Some(c) => c,
            None => {
                let new_conn = self.connect_or_restart()?;
                *ctrl = Some(new_conn);
                ctrl.as_mut().unwrap()
            }
        };

        let mut payload = Vec::with_capacity(4 + model_id.len());
        payload.extend_from_slice(&ch.to_be_bytes());
        payload.extend_from_slice(model_id.as_bytes());

        if let Err(e) = conn.send_request(CMD_SET_CHANNEL_MODEL, &payload) {
            *ctrl = None;
            return Err(format!("ipc 发送命令失败: {e}"));
        }

        let (resp_cmd, resp_payload) = match conn.read_response() {
            Ok(r) => r,
            Err(e) => {
                *ctrl = None;
                return Err(format!("ipc 接收响应失败: {e}"));
            }
        };

        if resp_cmd != RESP_STATUS || resp_payload.len() < 4 {
            *ctrl = None;
            return Err(format!("ipc 响应错误: cmd={resp_cmd:#x}"));
        }

        let status = i32::from_be_bytes([
            resp_payload[0],
            resp_payload[1],
            resp_payload[2],
            resp_payload[3],
        ]);
        if status < 0 {
            return Err(format!("算法命令 (SET_CHANNEL_MODEL, ch={ch}, model={model_id}) 执行失败: {status}"));
        }
        {
            let mut states = self.channel_states.lock().unwrap();
            let entry = states
                .entry(ch)
                .or_insert_with(|| ("h264".to_string(), None));
            entry.1 = Some(model_id.to_string());
        }
        Ok(())
    }

    pub fn list_models(&self) -> Result<Vec<ModelItem>, String> {
        let mut ctrl = self.control_client.lock().unwrap();
        let conn = match ctrl.as_mut() {
            Some(c) => c,
            None => {
                let new_conn = self.connect_or_restart()?;
                *ctrl = Some(new_conn);
                ctrl.as_mut().unwrap()
            }
        };

        if let Err(e) = conn.send_request(CMD_LIST_MODELS, &[]) {
            *ctrl = None;
            return Err(format!("ipc 发送命令失败: {e}"));
        }

        let (resp_cmd, resp_payload) = match conn.read_response() {
            Ok(r) => r,
            Err(e) => {
                *ctrl = None;
                return Err(format!("ipc 接收响应失败: {e}"));
            }
        };

        if resp_cmd != RESP_DETECT_RESULT || resp_payload.len() < 24 {
            *ctrl = None;
            return Err(format!("ipc 响应错误: cmd={resp_cmd:#x}"));
        }

        let json_len = u32::from_be_bytes([
            resp_payload[20],
            resp_payload[21],
            resp_payload[22],
            resp_payload[23],
        ]) as usize;

        if resp_payload.len() < 24 + json_len {
            *ctrl = None;
            return Err("ipc 响应截断".to_string());
        }

        let json_bytes = &resp_payload[24..24 + json_len];
        let raw_items: Vec<RawModelItem> = serde_json::from_slice(json_bytes).unwrap_or_default();
        let models: Vec<ModelItem> = raw_items
            .into_iter()
            .map(|item| match item {
                RawModelItem::Simple(s) => ModelItem { id: s.clone(), name: s, classes: Vec::new() },
                RawModelItem::Detailed { id, name, classes } => {
                    let n = name.unwrap_or_else(|| id.clone());
                    ModelItem { id, name: n, classes }
                }
            })
            .collect();
        Ok(models)
    }

    pub fn flush_channel(&self, ch: u32) -> Result<(), String> {
        self.call_simple_cmd(CMD_FLUSH_CHANNEL, ch)
    }

    pub fn release_channel(&self, ch: u32) -> Result<(), String> {
        let _ = self.call_simple_cmd(CMD_RELEASE_CHANNEL, ch);
        self.feed_clients.lock().unwrap().remove(&ch);
        self.detect_clients.lock().unwrap().remove(&ch);
        self.channel_states.lock().unwrap().remove(&ch);
        Ok(())
    }

    pub fn create_all(&self, total_streams: u32) -> Result<(), String> {
        self.init_engine()?;
        for ch in 0..total_streams {
            self.create_channel(ch)?;
        }
        Ok(())
    }

    pub fn release_all(&self) -> Result<(), String> {
        let _ = self.call_simple_cmd(CMD_RELEASE_ALL, 0);
        self.channel_states.lock().unwrap().clear();
        self.deinit_engine()
    }

    fn call_control_status(&self, cmd: u8, payload: &[u8]) -> Result<i32, String> {
        let mut ctrl = self.control_client.lock().unwrap();
        let conn = match ctrl.as_mut() {
            Some(c) => c,
            None => {
                let new_conn = self.connect_or_restart()?;
                *ctrl = Some(new_conn);
                ctrl.as_mut().unwrap()
            }
        };

        if let Err(e) = conn.send_request(cmd, payload) {
            *ctrl = None;
            return Err(format!("ipc 发送命令失败: {e}"));
        }

        let (resp_cmd, resp_payload) = match conn.read_response() {
            Ok(r) => r,
            Err(e) => {
                *ctrl = None;
                return Err(format!("ipc 接收响应失败: {e}"));
            }
        };

        if resp_cmd != RESP_STATUS || resp_payload.len() < 4 {
            *ctrl = None;
            return Err(format!("ipc 响应错误: cmd={resp_cmd:#x}"));
        }

        let status = i32::from_be_bytes([
            resp_payload[0],
            resp_payload[1],
            resp_payload[2],
            resp_payload[3],
        ]);
        if status < 0 {
            return Err(format!("算法命令 ({cmd:#x}) 执行失败: {status}"));
        }
        Ok(status)
    }

    pub fn teach_list(&self) -> Result<Vec<TeachTemplateItem>, String> {
        let mut ctrl = self.control_client.lock().unwrap();
        let conn = match ctrl.as_mut() {
            Some(c) => c,
            None => {
                let new_conn = self.connect_or_restart()?;
                *ctrl = Some(new_conn);
                ctrl.as_mut().unwrap()
            }
        };

        if let Err(e) = conn.send_request(CMD_TEACH_LIST, &[]) {
            *ctrl = None;
            return Err(format!("ipc 发送命令失败: {e}"));
        }

        let (resp_cmd, resp_payload) = match conn.read_response() {
            Ok(r) => r,
            Err(e) => {
                *ctrl = None;
                return Err(format!("ipc 接收响应失败: {e}"));
            }
        };

        if resp_cmd != RESP_DETECT_RESULT || resp_payload.len() < 24 {
            *ctrl = None;
            return Err(format!("ipc 响应错误: cmd={resp_cmd:#x}"));
        }

        let status = i32::from_be_bytes([
            resp_payload[0],
            resp_payload[1],
            resp_payload[2],
            resp_payload[3],
        ]);
        if status < 0 {
            return Err(format!("获取示教模板列表失败: {status}"));
        }

        let json_len = u32::from_be_bytes([
            resp_payload[20],
            resp_payload[21],
            resp_payload[22],
            resp_payload[23],
        ]) as usize;
        if resp_payload.len() < 24 + json_len {
            *ctrl = None;
            return Err("ipc 响应截断".to_string());
        }

        let items: Vec<TeachTemplateItem> =
            serde_json::from_slice(&resp_payload[24..24 + json_len]).unwrap_or_default();
        Ok(items)
    }

    pub fn teach_add(
        &self,
        ch: u32,
        left: i32,
        top: i32,
        right: i32,
        bottom: i32,
        threshold: Option<f32>,
        label: &str,
    ) -> Result<i32, String> {
        let thresh_x1000 = threshold
            .filter(|&v| v > 0.0 && v <= 1.0)
            .map(|v| (v * 1000.0).round() as u32)
            .unwrap_or(0);

        let mut payload = Vec::with_capacity(24 + label.len());
        payload.extend_from_slice(&ch.to_be_bytes());
        payload.extend_from_slice(&left.to_be_bytes());
        payload.extend_from_slice(&top.to_be_bytes());
        payload.extend_from_slice(&right.to_be_bytes());
        payload.extend_from_slice(&bottom.to_be_bytes());
        payload.extend_from_slice(&thresh_x1000.to_be_bytes());
        payload.extend_from_slice(label.as_bytes());
        self.call_control_status(CMD_TEACH_ADD, &payload)
    }

    pub fn teach_delete(&self, index: u32) -> Result<(), String> {
        self.call_control_status(CMD_TEACH_DELETE, &index.to_be_bytes())
            .map(|_| ())
    }

    pub fn teach_clear(&self) -> Result<(), String> {
        self.call_control_status(CMD_TEACH_CLEAR, &[]).map(|_| ())
    }

    pub fn teach_set_config(&self, cfg: &TeachConfig) -> Result<(), String> {
        let payload = Self::encode_teach_config(cfg);
        self.call_control_status(CMD_TEACH_SET_CONFIG, &payload)
            .map(|_| {
                *self.last_teach_config.lock().unwrap() = Some(cfg.clone());
            })
    }

    pub fn teach_reload(&self) -> Result<(), String> {
        self.call_control_status(CMD_TEACH_RELOAD, &[]).map(|_| ())
    }

    fn call_control_json(&self, cmd: u8, payload: &[u8]) -> Result<String, String> {
        let mut ctrl = self.control_client.lock().unwrap();
        let conn = match ctrl.as_mut() {
            Some(c) => c,
            None => {
                let new_conn = self.connect_or_restart()?;
                *ctrl = Some(new_conn);
                ctrl.as_mut().unwrap()
            }
        };

        if let Err(e) = conn.send_request(cmd, payload) {
            *ctrl = None;
            return Err(format!("ipc 发送命令失败: {e}"));
        }

        let (resp_cmd, resp_payload) = match conn.read_response() {
            Ok(r) => r,
            Err(e) => {
                *ctrl = None;
                return Err(format!("ipc 接收响应失败: {e}"));
            }
        };

        if resp_cmd != RESP_DETECT_RESULT || resp_payload.len() < 24 {
            *ctrl = None;
            return Err(format!("ipc 响应错误: cmd={resp_cmd:#x}"));
        }

        let status = i32::from_be_bytes([
            resp_payload[0],
            resp_payload[1],
            resp_payload[2],
            resp_payload[3],
        ]);
        let json_len = u32::from_be_bytes([
            resp_payload[20],
            resp_payload[21],
            resp_payload[22],
            resp_payload[23],
        ]) as usize;
        if resp_payload.len() < 24 + json_len {
            *ctrl = None;
            return Err("ipc 响应截断".to_string());
        }
        let text = String::from_utf8_lossy(&resp_payload[24..24 + json_len]).to_string();
        if status < 0 {
            return Err(if text.is_empty() {
                format!("算法命令 ({cmd:#x}) 执行失败: {status}")
            } else {
                text
            });
        }
        Ok(text)
    }

    pub fn teach_snapshot(&self, ch: u32) -> Result<serde_json::Value, String> {
        let text = self.call_control_json(CMD_TEACH_SNAPSHOT, &ch.to_be_bytes())?;
        serde_json::from_str(&text).map_err(|e| format!("解析抓拍 JSON 失败: {e}"))
    }

    pub fn teach_get_thumb_b64(&self, index: u32) -> Result<String, String> {
        self.call_control_json(CMD_TEACH_GET_THUMB, &index.to_be_bytes())
    }

    pub fn bin_to_img_stream(
        &self,
        ch: u32,
        packet_data: &[u8],
        frame_idx: u64,
        pts_ms: i64,
    ) -> Result<(), String> {
        if packet_data.is_empty() {
            return Ok(());
        }

        let mut payload = Vec::with_capacity(20 + packet_data.len());
        payload.extend_from_slice(&ch.to_be_bytes());
        payload.extend_from_slice(&frame_idx.to_be_bytes());
        payload.extend_from_slice(&pts_ms.to_be_bytes());
        payload.extend_from_slice(packet_data);

        for attempt in 0..2 {
            let client_arc = {
                let map = self.feed_clients.lock().unwrap();
                map.get(&ch).cloned()
            };
            let client_arc = match client_arc {
                Some(c) => c,
                None => {
                    let conn = match self.connect_or_restart() {
                        Ok(c) => c,
                        Err(e) => {
                            if attempt == 0 {
                                std::thread::sleep(Duration::from_millis(150));
                                continue;
                            }
                            return Err(format!("连接送帧通道 (ch={ch}) 失败: {e}"));
                        }
                    };
                    let arc = Arc::new(Mutex::new(conn));
                    let mut map = self.feed_clients.lock().unwrap();
                    map.entry(ch).or_insert(Arc::clone(&arc)).clone()
                }
            };

            let mut conn = client_arc.lock().unwrap();
            if let Err(e) = conn.send_request(CMD_FEED_PACKET, &payload) {
                drop(conn);
                self.feed_clients.lock().unwrap().remove(&ch);
                if attempt == 0 {
                    std::thread::sleep(Duration::from_millis(150));
                    continue;
                }
                return Err(format!("送流失败 (ch={ch}): {e}"));
            }

            match conn.read_response() {
                Ok((resp_cmd, resp_payload)) => {
                    if resp_cmd != RESP_STATUS || resp_payload.len() < 4 {
                        drop(conn);
                        self.feed_clients.lock().unwrap().remove(&ch);
                        return Err(format!("送流响应异常 (ch={ch}): {resp_cmd:#x}"));
                    }
                    let status = i32::from_be_bytes([
                        resp_payload[0],
                        resp_payload[1],
                        resp_payload[2],
                        resp_payload[3],
                    ]);
                    if status < 0 {
                        return Err(format!("vpu 送流返回错误码 (ch={ch}): {status}"));
                    }
                    return Ok(());
                }
                Err(e) => {
                    drop(conn);
                    self.feed_clients.lock().unwrap().remove(&ch);
                    if attempt == 0 {
                        std::thread::sleep(Duration::from_millis(150));
                        continue;
                    }
                    return Err(format!("送流等待响应失败 (ch={ch}): {e}"));
                }
            }
        }

        Err(format!("送流失败 (ch={ch})"))
    }

    pub fn detect_img_bin(&self, ch: u32) -> Result<(Option<String>, u64, i64), String> {
        let payload = ch.to_be_bytes();

        for attempt in 0..2 {
            let client_arc = {
                let map = self.detect_clients.lock().unwrap();
                map.get(&ch).cloned()
            };
            let client_arc = match client_arc {
                Some(c) => c,
                None => {
                    let conn = match self.connect_or_restart() {
                        Ok(c) => c,
                        Err(e) => {
                            if attempt == 0 {
                                std::thread::sleep(Duration::from_millis(150));
                                continue;
                            }
                            return Err(format!("连接检测通道 (ch={ch}) 失败: {e}"));
                        }
                    };
                    let arc = Arc::new(Mutex::new(conn));
                    let mut map = self.detect_clients.lock().unwrap();
                    map.entry(ch).or_insert(Arc::clone(&arc)).clone()
                }
            };

            let mut conn = client_arc.lock().unwrap();
            if let Err(e) = conn.send_request(CMD_DETECT_LATEST, &payload) {
                drop(conn);
                self.detect_clients.lock().unwrap().remove(&ch);
                if attempt == 0 {
                    std::thread::sleep(Duration::from_millis(150));
                    continue;
                }
                return Err(format!("请求检测结果失败 (ch={ch}): {e}"));
            }

            match conn.read_response() {
                Ok((resp_cmd, resp_payload)) => {
                    if resp_cmd != RESP_DETECT_RESULT || resp_payload.len() < 24 {
                        drop(conn);
                        self.detect_clients.lock().unwrap().remove(&ch);
                        return Err(format!("检测响应异常 (ch={ch}): {resp_cmd:#x}"));
                    }

                    let status = i32::from_be_bytes([
                        resp_payload[0],
                        resp_payload[1],
                        resp_payload[2],
                        resp_payload[3],
                    ]);
                    let out_frame_idx = u64::from_be_bytes([
                        resp_payload[4],
                        resp_payload[5],
                        resp_payload[6],
                        resp_payload[7],
                        resp_payload[8],
                        resp_payload[9],
                        resp_payload[10],
                        resp_payload[11],
                    ]);
                    let out_pts_ms = i64::from_be_bytes([
                        resp_payload[12],
                        resp_payload[13],
                        resp_payload[14],
                        resp_payload[15],
                        resp_payload[16],
                        resp_payload[17],
                        resp_payload[18],
                        resp_payload[19],
                    ]);
                    let json_len = u32::from_be_bytes([
                        resp_payload[20],
                        resp_payload[21],
                        resp_payload[22],
                        resp_payload[23],
                    ]) as usize;

                    if status < 0 {
                        return Err(format!("算法检测执行失败 (ch={ch}): {status}"));
                    }

                    if json_len == 0 {
                        return Ok((None, out_frame_idx, out_pts_ms));
                    }

                    if resp_payload.len() < 24 + json_len {
                        drop(conn);
                        self.detect_clients.lock().unwrap().remove(&ch);
                        return Err(format!(
                            "检测响应数据截断 (ch={ch}): expected {}, got {}",
                            24 + json_len,
                            resp_payload.len()
                        ));
                    }

                    let json_bytes = &resp_payload[24..24 + json_len];
                    let json_str = String::from_utf8_lossy(json_bytes)
                        .trim_end_matches('\0')
                        .trim()
                        .to_string();
                    let opt_json = if json_str.is_empty() {
                        None
                    } else {
                        Some(json_str)
                    };
                    return Ok((opt_json, out_frame_idx, out_pts_ms));
                }
                Err(e) => {
                    drop(conn);
                    self.detect_clients.lock().unwrap().remove(&ch);
                    if attempt == 0 {
                        std::thread::sleep(Duration::from_millis(150));
                        continue;
                    }
                    return Err(format!("读取检测响应失败 (ch={ch}): {e}"));
                }
            }
        }

        Err(format!("请求检测结果失败 (ch={ch})"))
    }
}
