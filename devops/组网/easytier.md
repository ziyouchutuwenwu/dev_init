# easytier

## 说明

[官网](https://easytier.cn/)

## 用法

### 启动

```sh
easytier-core \
  -d \
  --hostname host1 \
  --accept-dns true \
  --tld-dns-zone lan \
  --network-name net1 \
  --network-secret 123456 \
  -p tcp://161.33.207.13:51010 \
  -p udp://161.33.207.13:51010
```

### 查看

向本机正在运行的 easytier-core 查询节点列表

```sh
easytier-cli peer
```

### dns

强烈建议手动配置，避免多个干扰

```sh
# /etc/dnsmasq.d/easytier.conf
server=/lan/100.100.100.101
```

### 自建

创建中继服务器

```sh
# 隐私模式
# network-name 和 network-secret 必须一样才可以
easytier-core \
  --private-mode true \
  --network-name net1 \
  --network-secret 123456 \
  -l tcp://0.0.0.0:51010 \
  -l udp://0.0.0.0:51010
```
