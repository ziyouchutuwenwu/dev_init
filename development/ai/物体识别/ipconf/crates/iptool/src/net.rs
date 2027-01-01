use if_addrs::IfAddr;
use protocol::{normalize_mac, Request, Response, MAX_PACKET_SIZE};
use socket2::{Domain, Protocol, Socket, Type};
use std::collections::BTreeMap;
use std::net::{Ipv4Addr, SocketAddrV4, UdpSocket};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

/// A single discovered gateway NIC row displayed in the GUI table.
#[derive(Debug, Clone)]
pub struct DiscoveredDevice {
    pub hostname: String,
    pub iface_name: String,
    pub mac: String,
    pub is_wireless: bool,
    pub ip: Option<Ipv4Addr>,
    pub netmask: Option<Ipv4Addr>,
    pub gateway: Option<Ipv4Addr>,
    pub carrier: bool,
}

fn make_nonce() -> String {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    format!("{nanos:x}")
}

fn create_udp_socket(bind_addr: SocketAddrV4) -> std::io::Result<UdpSocket> {
    let socket = Socket::new(Domain::IPV4, Type::DGRAM, Some(Protocol::UDP))?;
    socket.set_reuse_address(true)?;
    socket.set_broadcast(true)?;
    socket.bind(&bind_addr.into())?;
    let std_sock: UdpSocket = socket.into();
    std_sock.set_read_timeout(Some(Duration::from_millis(80)))?;
    Ok(std_sock)
}

/// Build a shared wildcard receiver socket (`0.0.0.0:<ephemeral>`) plus per-NIC
/// sender sockets sharing that exact source port.
///
/// Why this is critical for cross-subnet discovery:
/// - On Linux/macOS, a socket bound to a specific unicast IP (e.g. `192.168.88.20`)
///   **drops** incoming `255.255.255.255` broadcast replies from a device on another subnet!
/// - A wildcard socket (`0.0.0.0:<port>`) **always** receives `255.255.255.255:<port>`
///   broadcast replies regardless of subnet.
/// - Per-NIC sender sockets ensure multi-homed laptops (Wi-Fi + Ethernet) send the
///   request out of every physical interface.
fn build_broadcast_io() -> Option<(UdpSocket, Vec<(UdpSocket, Vec<Ipv4Addr>)>)> {
    let recv_sock = create_udp_socket(SocketAddrV4::new(Ipv4Addr::UNSPECIFIED, 0)).ok()?;
    let local_port = recv_sock.local_addr().ok()?.port();

    let mut senders = Vec::new();
    let mut seen_ips = Vec::new();

    if let Ok(addrs) = if_addrs::get_if_addrs() {
        for iface in addrs {
            if iface.is_loopback() {
                continue;
            }
            if let IfAddr::V4(v4) = iface.addr {
                let ip = v4.ip;
                if ip.is_unspecified() || seen_ips.contains(&ip) {
                    continue;
                }
                seen_ips.push(ip);
                if let Ok(sock) = create_udp_socket(SocketAddrV4::new(ip, local_port)) {
                    let mut targets = vec![Ipv4Addr::BROADCAST];
                    if let Some(bcast) = v4.broadcast {
                        if bcast != Ipv4Addr::BROADCAST {
                            targets.push(bcast);
                        }
                    }
                    senders.push((sock, targets));
                }
            }
        }
    }

    Some((recv_sock, senders))
}

fn send_broadcast_payload(
    recv_sock: &UdpSocket,
    senders: &[(UdpSocket, Vec<Ipv4Addr>)],
    port: u16,
    payload: &[u8],
) {
    // Also send from the wildcard socket as a fallback.
    let _ = recv_sock.send_to(payload, SocketAddrV4::new(Ipv4Addr::BROADCAST, port));
    for (sock, targets) in senders {
        for target_ip in targets {
            let _ = sock.send_to(payload, SocketAddrV4::new(*target_ip, port));
        }
    }
}

/// Broadcast a `Discover` request across all active IPv4 NICs and collect responses.
pub fn discover_devices(port: u16, timeout: Duration) -> Result<Vec<DiscoveredDevice>, String> {
    let nonce = make_nonce();
    let req = Request::Discover {
        nonce: nonce.clone(),
    };
    let payload = serde_json::to_vec(&req).map_err(|e| format!("Serialize error: {e}"))?;

    let (recv_sock, mut senders) =
        build_broadcast_io().ok_or_else(|| "无法创建 UDP 广播 socket".to_string())?;

    send_broadcast_payload(&recv_sock, &senders, port, &payload);

    let deadline = Instant::now() + timeout;
    let mut buf = [0u8; MAX_PACKET_SIZE];
    let mut devices: BTreeMap<String, DiscoveredDevice> = BTreeMap::new();

    let mut parse_packet = |bytes: &[u8]| {
        if let Ok(Response::DeviceInfo {
            nonce: resp_nonce,
            hostname,
            interfaces,
        }) = serde_json::from_slice::<Response>(bytes)
        {
            if resp_nonce != nonce {
                return;
            }
            for iface in interfaces {
                let mac = normalize_mac(&iface.mac);
                devices.insert(
                    mac.clone(),
                    DiscoveredDevice {
                        hostname: hostname.clone(),
                        iface_name: iface.name,
                        mac,
                        is_wireless: iface.is_wireless,
                        ip: iface.ip,
                        netmask: iface.netmask,
                        gateway: iface.gateway,
                        carrier: iface.carrier,
                    },
                );
            }
        }
    };

    while Instant::now() < deadline {
        if let Ok((len, _)) = recv_sock.recv_from(&mut buf) {
            parse_packet(&buf[..len]);
        }
        for (sock, _) in &mut senders {
            if let Ok((len, _)) = sock.recv_from(&mut buf) {
                parse_packet(&buf[..len]);
            }
        }
    }

    Ok(devices.into_values().collect())
}

/// Broadcast a `SetIp` request targeted at a specific MAC address and wait for confirmation.
pub fn send_set_ip(
    port: u16,
    target_mac: &str,
    ip: Ipv4Addr,
    netmask: Ipv4Addr,
    gateway: Option<Ipv4Addr>,
    timeout: Duration,
) -> Result<String, String> {
    let nonce = make_nonce();
    let norm_mac = normalize_mac(target_mac);
    let req = Request::SetIp {
        nonce: nonce.clone(),
        target_mac: norm_mac.clone(),
        ip,
        netmask,
        gateway,
    };
    let payload = serde_json::to_vec(&req).map_err(|e| format!("Serialize error: {e}"))?;

    let (recv_sock, mut senders) =
        build_broadcast_io().ok_or_else(|| "无法创建 UDP 广播 socket".to_string())?;

    send_broadcast_payload(&recv_sock, &senders, port, &payload);

    let deadline = Instant::now() + timeout;
    let mut buf = [0u8; MAX_PACKET_SIZE];

    let check_packet = |bytes: &[u8]| -> Option<Result<String, String>> {
        if let Ok(Response::SetIpResult {
            nonce: resp_nonce,
            target_mac: resp_mac,
            ok,
            message,
            ip: applied_ip,
        }) = serde_json::from_slice::<Response>(bytes)
        {
            if resp_nonce != nonce || normalize_mac(&resp_mac) != norm_mac {
                return None;
            }
            if ok {
                let ip_text = applied_ip
                    .map(|v| v.to_string())
                    .unwrap_or_else(|| ip.to_string());
                return Some(Ok(format!(
                    "{} -> {ip_text}",
                    norm_mac.to_ascii_uppercase()
                )));
            } else {
                return Some(Err(format!("设备拒绝修改: {message}")));
            }
        }
        None
    };

    while Instant::now() < deadline {
        if let Ok((len, _)) = recv_sock.recv_from(&mut buf) {
            if let Some(res) = check_packet(&buf[..len]) {
                return res;
            }
        }
        for (sock, _) in &mut senders {
            if let Ok((len, _)) = sock.recv_from(&mut buf) {
                if let Some(res) = check_packet(&buf[..len]) {
                    return res;
                }
            }
        }
    }

    Err("等待设备确认超时（可能 IP 已切换成功，请重新点击扫描确认）".to_string())
}
