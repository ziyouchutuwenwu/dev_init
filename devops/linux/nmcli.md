# nmcli

## 说明

命令行下配置网络

## 用法

连接

```sh
nmcli device wifi connect NAME_XXX password PWD_XXX
```

查看

```sh
nmcli connection show
```

修改配置

```sh
nmcli connection modify xxxxxxxx \
    ipv4.addresses 192.168.1.100/24 \
    ipv4.gateway 192.168.1.1 \
    ipv4.dns "223.5.5.5 8.8.8.8" \
    ipv4.method manual \
    connection.autoconnect yes

nmcli connection modify xxxxxxxx \
    ipv4.method auto \
    ipv4.addresses "" \
    ipv4.gateway "" \
    ipv4.dns ""
```

加载配置

```sh
nmcli connection up xxxxxxxx
```
