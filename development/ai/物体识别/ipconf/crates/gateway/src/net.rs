use protocol::{netmask_to_prefix, normalize_mac, prefix_to_netmask, InterfaceInfo};
use std::collections::HashMap;
use std::fs;
use std::net::Ipv4Addr;
use std::path::Path;
use std::process::Command;

const SYS_CLASS_NET: &str = "/sys/class/net";

/// Read the system hostname with a safe fallback.
pub fn read_hostname() -> String {
    if let Ok(name) = fs::read_to_string("/etc/hostname") {
        let trimmed = name.trim();
        if !trimmed.is_empty() {
            return trimmed.to_string();
        }
    }
    if let Ok(output) = Command::new("hostname").output() {
        if output.status.success() {
            let s = String::from_utf8_lossy(&output.stdout).trim().to_string();
            if !s.is_empty() {
                return s;
            }
        }
    }
    "linux-gateway".to_string()
}

/// Check if a `/sys/class/net/<name>` directory corresponds to a physical Ethernet/Wi-Fi NIC.
///
/// Criteria (100% kernel-based, never relies on interface naming like `eth0` or `wlan0`):
/// 1. `<name>/device` exists (excludes lo, docker, veth, bridges, tun/tap, wg, etc.)
/// 2. `<name>/type` == `1` (`ARPHRD_ETHER`)
fn is_physical_nic(dir: &Path) -> bool {
    if !dir.join("device").exists() {
        return false;
    }
    let iface_type = match fs::read_to_string(dir.join("type")) {
        Ok(s) => s.trim().to_string(),
        Err(_) => return false,
    };
    iface_type == "1"
}

/// Returns `true` if the NIC is a wireless (Wi-Fi) interface.
fn is_wireless_nic(dir: &Path) -> bool {
    dir.join("wireless").exists() || dir.join("phy80211").exists()
}

/// List all physical network interfaces (wired Ethernet and Wi-Fi) with their current IPv4 settings.
pub fn list_physical_interfaces() -> Vec<InterfaceInfo> {
    let entries = match fs::read_dir(SYS_CLASS_NET) {
        Ok(e) => e,
        Err(_) => return Vec::new(),
    };

    let addrs = read_ipv4_addrs();
    let gateways = read_default_gateways();
    let mut result = Vec::new();

    for entry in entries.flatten() {
        let dir = entry.path();
        if !is_physical_nic(&dir) {
            continue;
        }
        let name = entry.file_name().to_string_lossy().to_string();
        let mac = fs::read_to_string(dir.join("address"))
            .map(|s| normalize_mac(&s))
            .unwrap_or_default();
        if mac.is_empty() || mac == "00:00:00:00:00:00" {
            continue;
        }
        let is_wireless = is_wireless_nic(&dir);
        let operstate = fs::read_to_string(dir.join("operstate"))
            .map(|s| s.trim().to_string())
            .unwrap_or_default();
        // Some Wi-Fi drivers (e.g. RK3576 wlan0) report carrier=1 while dormant/disconnected.
        let carrier = fs::read_to_string(dir.join("carrier"))
            .map(|s| s.trim() == "1")
            .unwrap_or(false)
            && operstate == "up";
        let (ip, netmask) = addrs
            .get(&name)
            .copied()
            .map(|(ip, mask)| (Some(ip), Some(mask)))
            .unwrap_or((None, None));
        let gateway = gateways.get(&name).copied();

        result.push(InterfaceInfo {
            name,
            mac,
            is_wireless,
            ip,
            netmask,
            gateway,
            carrier,
        });
    }

    result.sort_by(|a, b| a.name.cmp(&b.name));
    result
}

/// Find the current interface name corresponding to a normalized MAC address.
pub fn find_interface_by_mac(target_mac: &str) -> Option<String> {
    let normalized = normalize_mac(target_mac);
    list_physical_interfaces()
        .into_iter()
        .find(|iface| iface.mac == normalized)
        .map(|iface| iface.name)
}

/// Read the primary IPv4 address and netmask for each interface using `ip -4 addr show`.
/// Uses text output so it works across GNU iproute2 and minimal BusyBox images.
fn read_ipv4_addrs() -> HashMap<String, (Ipv4Addr, Ipv4Addr)> {
    let mut map = HashMap::new();
    let output = match Command::new("ip").args(["-4", "addr", "show"]).output() {
        Ok(o) if o.status.success() => o,
        _ => return map,
    };
    let text = String::from_utf8_lossy(&output.stdout);
    let mut current_iface: Option<String> = None;

    for line in text.lines() {
        let trimmed = line.trim();
        if let Some(after_colon) = line.split_once(": ") {
            if after_colon.0.trim().chars().all(|c| c.is_ascii_digit()) {
                let raw_name = after_colon
                    .1
                    .split(':')
                    .next()
                    .unwrap_or("")
                    .split('@')
                    .next()
                    .unwrap_or("")
                    .trim();
                current_iface = if raw_name.is_empty() {
                    None
                } else {
                    Some(raw_name.to_string())
                };
                continue;
            }
        }
        if let Some(ref iface) = current_iface {
            if trimmed.starts_with("inet ") && !map.contains_key(iface) {
                let mut parts = trimmed.split_whitespace();
                let _ = parts.next(); // "inet"
                if let Some(cidr) = parts.next() {
                    if let Some((ip_str, prefix_str)) = cidr.split_once('/') {
                        if let (Ok(ip), Ok(prefix)) =
                            (ip_str.parse::<Ipv4Addr>(), prefix_str.parse::<u8>())
                        {
                            if let Some(mask) = prefix_to_netmask(prefix) {
                                map.insert(iface.clone(), (ip, mask));
                            }
                        }
                    }
                }
            }
        }
    }
    map
}

/// Read default IPv4 gateway per interface using `ip -4 route show default`.
fn read_default_gateways() -> HashMap<String, Ipv4Addr> {
    let mut map = HashMap::new();
    let output = match Command::new("ip")
        .args(["-4", "route", "show", "default"])
        .output()
    {
        Ok(o) if o.status.success() => o,
        _ => return map,
    };
    let text = String::from_utf8_lossy(&output.stdout);
    for line in text.lines() {
        let tokens: Vec<&str> = line.split_whitespace().collect();
        let mut via: Option<Ipv4Addr> = None;
        let mut dev: Option<String> = None;
        let mut i = 0;
        while i + 1 < tokens.len() {
            match tokens[i] {
                "via" => {
                    via = tokens[i + 1].parse::<Ipv4Addr>().ok();
                    i += 2;
                }
                "dev" => {
                    dev = Some(tokens[i + 1].to_string());
                    i += 2;
                }
                _ => {
                    i += 1;
                }
            }
        }
        if let (Some(iface), Some(gw)) = (dev, via) {
            map.entry(iface).or_insert(gw);
        }
    }
    map
}

/// Apply static IPv4 configuration directly through the Linux kernel via `iproute2` (`ip`).
/// Works uniformly on Ubuntu, Debian, Armbian, Alpine, Buildroot, and Yocto.
pub fn apply_static_ip(
    iface: &str,
    ip: Ipv4Addr,
    netmask: Ipv4Addr,
    gateway: Option<Ipv4Addr>,
) -> Result<(), String> {
    let prefix = netmask_to_prefix(netmask)
        .ok_or_else(|| format!("Invalid netmask: {netmask}"))?;
    let cidr = format!("{ip}/{prefix}");

    run_ip(&["link", "set", "dev", iface, "up"])?;
    run_ip(&["-4", "addr", "flush", "dev", iface])?;
    run_ip(&["-4", "addr", "add", &cidr, "dev", iface])?;

    if let Some(gw) = gateway {
        run_ip(&[
            "-4",
            "route",
            "replace",
            "default",
            "via",
            &gw.to_string(),
            "dev",
            iface,
        ])?;
    }
    Ok(())
}

fn run_ip(args: &[&str]) -> Result<(), String> {
    let output = Command::new("ip")
        .args(args)
        .output()
        .map_err(|e| format!("Failed to execute `ip {}`: {e}", args.join(" ")))?;
    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr).trim().to_string();
        return Err(format!("`ip {}` failed: {stderr}", args.join(" ")));
    }
    Ok(())
}
