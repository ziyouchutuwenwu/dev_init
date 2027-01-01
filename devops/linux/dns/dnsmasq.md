# dnsmasq

## 说明

dns 分流

## 配置

/etc/dnsmasq.conf

```conf
interface=lo
bind-dynamic

conf-dir=/etc/dnsmasq.d/,*.conf
```

default.conf

```conf
no-resolv
server=xx.xx.xx.xx
```

xx.conf

```conf
server=/xx.com/192.168.9.253
```
