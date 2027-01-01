# dns

## 说明

禁止自动设置 dns

## 分类

### NetworkManager

```sh
/etc/NetworkManager/conf.d/99-no-dns.conf
```

```ini
[main]
dns=none
```

### openresolv

```sh
/etc/resolvconf.conf
```

```conf
resolvconf=NO
```

## 手动设置

```sh
/etc/resolv.conf
```

```sh
nameserver xx.xx.xx.xx
```

## 测试

```sh
dig @127.0.0.1 -p 53 xxx.com +nocookie +time=3 +short
```
