# tailscale

## 说明

[官网](https://tailscale.com)

跨网段组网

## 步骤

### 安装

```sh
curl -fsSL https://tailscale.com/install.sh | sh
```

[绿色版](https://pkgs.tailscale.com/stable/#static)

### 运行

每次开机都需要运行

```sh
sudo tailscaled
```

### 添加

运行一次，写入配置

```sh
# sudo tailscale set --operator=$USER
# 本机用，远程机器可以不加参数
tailscale up --accept-dns=false --netfilter-mode=off
```

[key 模式](https://console.tailscale.com/admin/settings/keys)

```sh
# reusable  打开
tailscale up --authkey=xxxx --accept-dns=false --netfilter-mode=off
```

禁止过期

```sh
登录网站, 选中 device, 点击 disable key expiry
```

查看 dns

```sh
tailscale status --json | grep MagicDNSSuffix
```

手动配置

```sh
# /etc/dnsmasq.d/tailscale.conf
server=/ts.net/100.100.100.100
```

### 注销

```sh
# 临时下线
tailscale down

# 注销
tailscale logout
```

### 清理

删除配置

```sh
sudo rm -rf /var/lib/tailscale /var/run/tailscale
```
