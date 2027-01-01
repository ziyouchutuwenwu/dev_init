use serde::{Deserialize, Serialize};
use std::net::Ipv4Addr;

/// Default UDP port used for LAN broadcast discovery and IP configuration.
pub const DEFAULT_PORT: u16 = 37020;

/// Maximum UDP datagram payload size we expect to read.
pub const MAX_PACKET_SIZE: usize = 8192;

/// Information about a single physical wired Ethernet interface on the gateway.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct InterfaceInfo {
    pub name: String,
    pub mac: String,
    pub is_wireless: bool,
    pub ip: Option<Ipv4Addr>,
    pub netmask: Option<Ipv4Addr>,
    pub gateway: Option<Ipv4Addr>,
    pub carrier: bool,
}

/// Request sent by `iptool` over UDP broadcast.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "cmd", rename_all = "snake_case")]
pub enum Request {
    Discover {
        nonce: String,
    },
    SetIp {
        nonce: String,
        target_mac: String,
        ip: Ipv4Addr,
        netmask: Ipv4Addr,
        gateway: Option<Ipv4Addr>,
    },
}

/// Response sent by `gateway` over UDP broadcast.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Response {
    DeviceInfo {
        nonce: String,
        hostname: String,
        interfaces: Vec<InterfaceInfo>,
    },
    SetIpResult {
        nonce: String,
        target_mac: String,
        ok: bool,
        message: String,
        ip: Option<Ipv4Addr>,
    },
}

/// Normalize a MAC address to lowercase colon-separated format (`aa:bb:cc:dd:ee:ff`).
pub fn normalize_mac(mac: &str) -> String {
    let hex: String = mac
        .chars()
        .filter(|c| c.is_ascii_hexdigit())
        .map(|c| c.to_ascii_lowercase())
        .collect();
    if hex.len() == 12 {
        format!(
            "{}:{}:{}:{}:{}:{}",
            &hex[0..2],
            &hex[2..4],
            &hex[4..6],
            &hex[6..8],
            &hex[8..10],
            &hex[10..12]
        )
    } else {
        mac.trim().to_ascii_lowercase()
    }
}

/// Convert a dotted IPv4 netmask (e.g. `255.255.255.0`) to a CIDR prefix length (e.g. `24`).
/// Returns `None` if the mask is not contiguous.
pub fn netmask_to_prefix(mask: Ipv4Addr) -> Option<u8> {
    let bits = u32::from(mask);
    let ones = bits.leading_ones();
    let expected = if ones == 0 {
        0u32
    } else {
        u32::MAX << (32 - ones)
    };
    if bits == expected && ones >= 1 && ones <= 32 {
        Some(ones as u8)
    } else {
        None
    }
}

/// Convert a CIDR prefix length (0..=32) to a dotted IPv4 netmask.
pub fn prefix_to_netmask(prefix: u8) -> Option<Ipv4Addr> {
    if prefix > 32 {
        return None;
    }
    let bits = if prefix == 0 {
        0u32
    } else {
        u32::MAX << (32 - prefix)
    };
    Some(Ipv4Addr::from(bits))
}

/// Validate that an IPv4 address is a usable unicast host address.
pub fn validate_host_ip(ip: Ipv4Addr) -> Result<(), &'static str> {
    if ip.is_unspecified() {
        return Err("IP address cannot be 0.0.0.0");
    }
    if ip.is_broadcast() {
        return Err("IP address cannot be 255.255.255.255");
    }
    if ip.is_multicast() {
        return Err("IP address cannot be multicast");
    }
    if ip.is_loopback() {
        return Err("IP address cannot be loopback");
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_normalize_mac() {
        assert_eq!(normalize_mac("AA-BB-CC-DD-EE-FF"), "aa:bb:cc:dd:ee:ff");
        assert_eq!(normalize_mac("aabb.ccdd.eeff"), "aa:bb:cc:dd:ee:ff");
        assert_eq!(normalize_mac(" 00:11:22:33:44:55 "), "00:11:22:33:44:55");
    }

    #[test]
    fn test_netmask_prefix_roundtrip() {
        assert_eq!(netmask_to_prefix(Ipv4Addr::new(255, 255, 255, 0)), Some(24));
        assert_eq!(netmask_to_prefix(Ipv4Addr::new(255, 255, 0, 0)), Some(16));
        assert_eq!(netmask_to_prefix(Ipv4Addr::new(255, 0, 255, 0)), None);
        assert_eq!(prefix_to_netmask(24), Some(Ipv4Addr::new(255, 255, 255, 0)));
        assert_eq!(prefix_to_netmask(33), None);
    }
}
