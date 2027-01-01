use protocol::normalize_mac;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fs;
use std::io;
use std::net::Ipv4Addr;
use std::path::Path;

/// Desired static IPv4 configuration for a single NIC identified by its MAC address.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SavedInterfaceConfig {
    pub ip: Ipv4Addr,
    pub netmask: Ipv4Addr,
    pub gateway: Option<Ipv4Addr>,
}

/// Persistent configuration stored on disk (e.g. `/etc/ipconf/network.json`).
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct PersistedConfig {
    /// Keyed by normalized lowercase MAC address (`aa:bb:cc:dd:ee:ff`).
    pub interfaces: BTreeMap<String, SavedInterfaceConfig>,
}

impl PersistedConfig {
    pub fn load(path: &Path) -> io::Result<Self> {
        if !path.exists() {
            return Ok(Self::default());
        }
        let data = fs::read_to_string(path)?;
        let mut cfg: Self = serde_json::from_str(&data)
            .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))?;
        // Ensure all keys are normalized.
        let normalized = cfg
            .interfaces
            .into_iter()
            .map(|(k, v)| (normalize_mac(&k), v))
            .collect();
        cfg.interfaces = normalized;
        Ok(cfg)
    }

    pub fn save(&self, path: &Path) -> io::Result<()> {
        if let Some(parent) = path.parent() {
            if !parent.as_os_str().is_empty() {
                fs::create_dir_all(parent)?;
            }
        }
        let content = serde_json::to_string_pretty(self)
            .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))?;
        let tmp_path = path.with_extension("json.tmp");
        fs::write(&tmp_path, content)?;
        fs::rename(&tmp_path, path)?;
        Ok(())
    }

    pub fn set_interface(&mut self, mac: &str, cfg: SavedInterfaceConfig) {
        self.interfaces.insert(normalize_mac(mac), cfg);
    }
}
