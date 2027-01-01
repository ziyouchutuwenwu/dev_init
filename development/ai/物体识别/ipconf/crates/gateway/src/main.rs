mod config;
mod net;

use config::{PersistedConfig, SavedInterfaceConfig};
use protocol::{
    netmask_to_prefix, normalize_mac, validate_host_ip, Request, Response, DEFAULT_PORT,
    MAX_PACKET_SIZE,
};
use socket2::{Domain, Protocol, Socket, Type};
use std::env;
use std::net::{Ipv4Addr, SocketAddr, SocketAddrV4, UdpSocket};
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

struct Options {
    port: u16,
    config_path: PathBuf,
    watchdog_secs: u64,
}

impl Options {
    fn from_args_and_env() -> Self {
        let mut port = env::var("IPCONF_PORT")
            .ok()
            .and_then(|s| s.parse::<u16>().ok())
            .unwrap_or(DEFAULT_PORT);
        let mut config_path = env::var("IPCONF_CONFIG")
            .map(PathBuf::from)
            .unwrap_or_else(|_| PathBuf::from("/etc/ipconf/network.json"));
        let mut watchdog_secs = env::var("IPCONF_WATCHDOG_SECS")
            .ok()
            .and_then(|s| s.parse::<u64>().ok())
            .unwrap_or(10);

        let args: Vec<String> = env::args().collect();
        let mut i = 1;
        while i < args.len() {
            match args[i].as_str() {
                "--port" if i + 1 < args.len() => {
                    if let Ok(p) = args[i + 1].parse::<u16>() {
                        port = p;
                    }
                    i += 2;
                }
                "--config" if i + 1 < args.len() => {
                    config_path = PathBuf::from(&args[i + 1]);
                    i += 2;
                }
                "--watchdog-secs" if i + 1 < args.len() => {
                    if let Ok(s) = args[i + 1].parse::<u64>() {
                        watchdog_secs = s;
                    }
                    i += 2;
                }
                "--help" | "-h" => {
                    println!(
                        "ipconf gateway daemon\n\
                         Usage: gateway [OPTIONS]\n\
                         \n\
                         Options:\n\
                         \x20 --port <PORT>            UDP port (default: {DEFAULT_PORT}, env: IPCONF_PORT)\n\
                         \x20 --config <PATH>          Persistent config path (default: /etc/ipconf/network.json, env: IPCONF_CONFIG)\n\
                         \x20 --watchdog-secs <SECS>   Interval to re-check persisted IPs (0 to disable, default: 10)"
                    );
                    std::process::exit(0);
                }
                _ => {
                    i += 1;
                }
            }
        }

        Self {
            port,
            config_path,
            watchdog_secs,
        }
    }
}

fn create_broadcast_socket(port: u16) -> std::io::Result<UdpSocket> {
    let socket = Socket::new(Domain::IPV4, Type::DGRAM, Some(Protocol::UDP))?;
    socket.set_reuse_address(true)?;
    socket.set_broadcast(true)?;
    let addr = SocketAddrV4::new(Ipv4Addr::UNSPECIFIED, port);
    socket.bind(&addr.into())?;
    Ok(socket.into())
}

fn send_reply(socket: &UdpSocket, src: SocketAddr, resp: &Response) {
    let payload = match serde_json::to_vec(resp) {
        Ok(b) => b,
        Err(e) => {
            eprintln!("[gateway] failed to serialize response: {e}");
            return;
        }
    };
    // Reply to BOTH:
    // 1. Broadcast (255.255.255.255:<src.port()>) for cross-subnet L2 discovery.
    // 2. Unicast (src) for same-subnet / same-host clients bound to a specific NIC IP
    //    (Linux drops 255.255.255.255 replies on sockets bound to a unicast IP).
    let broadcast_target = SocketAddrV4::new(Ipv4Addr::BROADCAST, src.port());
    if let Err(e) = socket.send_to(&payload, broadcast_target) {
        eprintln!("[gateway] broadcast reply to {broadcast_target} failed: {e}");
    }
    if let Err(e) = socket.send_to(&payload, src) {
        eprintln!("[gateway] unicast reply to {src} failed: {e}");
    }
}

fn reconcile_persisted_configs(cfg: &PersistedConfig) {
    if cfg.interfaces.is_empty() {
        return;
    }
    let current = net::list_physical_interfaces();
    for (mac, desired) in &cfg.interfaces {
        let iface = match current.iter().find(|i| i.mac == *mac) {
            Some(i) => i,
            None => continue,
        };
        let ip_matches = iface.ip == Some(desired.ip);
        let mask_matches = iface.netmask == Some(desired.netmask);
        let gw_matches = desired.gateway.is_none() || iface.gateway == desired.gateway;

        if !(ip_matches && mask_matches && gw_matches) {
            println!(
                "[gateway] reconciling {mac} ({}) -> {}/{} gw {:?}",
                iface.name, desired.ip, desired.netmask, desired.gateway
            );
            if let Err(e) =
                net::apply_static_ip(&iface.name, desired.ip, desired.netmask, desired.gateway)
            {
                eprintln!("[gateway] failed to reconcile {}: {e}", iface.name);
            }
        }
    }
}

fn main() {
    let opts = Options::from_args_and_env();
    println!(
        "[gateway] starting on UDP 0.0.0.0:{} (config={})",
        opts.port,
        opts.config_path.display()
    );

    let initial_cfg = match PersistedConfig::load(&opts.config_path) {
        Ok(c) => c,
        Err(e) => {
            eprintln!(
                "[gateway] failed to load {}: {e}; starting with empty config",
                opts.config_path.display()
            );
            PersistedConfig::default()
        }
    };

    // Apply persisted static IP configs immediately on boot.
    reconcile_persisted_configs(&initial_cfg);

    let shared_cfg = Arc::new(Mutex::new(initial_cfg));

    // Periodic watchdog to guard against DHCP / NetworkManager overwriting the static IP.
    if opts.watchdog_secs > 0 {
        let watchdog_cfg = Arc::clone(&shared_cfg);
        let interval = Duration::from_secs(opts.watchdog_secs);
        thread::spawn(move || loop {
            thread::sleep(interval);
            if let Ok(guard) = watchdog_cfg.lock() {
                reconcile_persisted_configs(&guard);
            }
        });
    }

    let socket = match create_broadcast_socket(opts.port) {
        Ok(s) => s,
        Err(e) => {
            eprintln!("[gateway] failed to bind UDP port {}: {e}", opts.port);
            std::process::exit(1);
        }
    };

    let mut buf = [0u8; MAX_PACKET_SIZE];
    loop {
        let (len, src) = match socket.recv_from(&mut buf) {
            Ok(v) => v,
            Err(e) => {
                eprintln!("[gateway] recv_from error: {e}");
                thread::sleep(Duration::from_millis(100));
                continue;
            }
        };

        let req: Request = match serde_json::from_slice(&buf[..len]) {
            Ok(r) => r,
            Err(_) => continue,
        };

        match req {
            Request::Discover { nonce } => {
                let resp = Response::DeviceInfo {
                    nonce,
                    hostname: net::read_hostname(),
                    interfaces: net::list_physical_interfaces(),
                };
                send_reply(&socket, src, &resp);
            }
            Request::SetIp {
                nonce,
                target_mac,
                ip,
                netmask,
                gateway,
            } => {
                let norm_mac = normalize_mac(&target_mac);
                let iface_name = match net::find_interface_by_mac(&norm_mac) {
                    Some(name) => name,
                    None => continue, // Not for this device.
                };

                if let Err(msg) = validate_host_ip(ip) {
                    let resp = Response::SetIpResult {
                        nonce,
                        target_mac: norm_mac,
                        ok: false,
                        message: msg.to_string(),
                        ip: None,
                    };
                    send_reply(&socket, src, &resp);
                    continue;
                }

                if netmask_to_prefix(netmask).is_none() {
                    let resp = Response::SetIpResult {
                        nonce,
                        target_mac: norm_mac,
                        ok: false,
                        message: format!("Invalid netmask: {netmask}"),
                        ip: None,
                    };
                    send_reply(&socket, src, &resp);
                    continue;
                }

                if let Some(gw) = gateway {
                    if let Err(msg) = validate_host_ip(gw) {
                        let resp = Response::SetIpResult {
                            nonce,
                            target_mac: norm_mac,
                            ok: false,
                            message: format!("Invalid gateway: {msg}"),
                            ip: None,
                        };
                        send_reply(&socket, src, &resp);
                        continue;
                    }
                }

                println!(
                    "[gateway] applying IP on {iface_name} ({norm_mac}): {ip}/{netmask} gw {gateway:?}"
                );
                let result = net::apply_static_ip(&iface_name, ip, netmask, gateway);
                match result {
                    Ok(()) => {
                        if let Ok(mut guard) = shared_cfg.lock() {
                            guard.set_interface(
                                &norm_mac,
                                SavedInterfaceConfig {
                                    ip,
                                    netmask,
                                    gateway,
                                },
                            );
                            if let Err(e) = guard.save(&opts.config_path) {
                                eprintln!(
                                    "[gateway] applied IP but failed to save {}: {e}",
                                    opts.config_path.display()
                                );
                            }
                        }
                        let resp = Response::SetIpResult {
                            nonce,
                            target_mac: norm_mac,
                            ok: true,
                            message: format!("Applied on {iface_name}"),
                            ip: Some(ip),
                        };
                        // Send confirmation immediately and repeat briefly over broadcast
                        // so the reply still reaches iptool after the IP/route transition.
                        send_reply(&socket, src, &resp);
                        for delay_ms in [150u64, 400u64] {
                            thread::sleep(Duration::from_millis(delay_ms));
                            let bcast = SocketAddrV4::new(Ipv4Addr::BROADCAST, src.port());
                            let _ = serde_json::to_vec(&resp)
                                .map(|payload| socket.send_to(&payload, bcast));
                        }
                    }
                    Err(err) => {
                        eprintln!("[gateway] failed to apply IP on {iface_name}: {err}");
                        let resp = Response::SetIpResult {
                            nonce,
                            target_mac: norm_mac,
                            ok: false,
                            message: err,
                            ip: None,
                        };
                        send_reply(&socket, src, &resp);
                    }
                }
            }
        }
    }
}
