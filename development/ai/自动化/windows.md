# windows

## 说明

windows 下，用 ai 工具，实现自动化操作

## 步骤

```sh
powershell -ExecutionPolicy ByPass -c "irm https://astral.sh/uv/install.ps1 | iex"
$env:Path = "C:\Users\mmc\.local\bin;$env:Path"
```

安装 windows-mcp

```sh
$env:UV_DEFAULT_INDEX = "https://pypi.tuna.tsinghua.edu.cn/simple"
uv tool install windows-mcp
```

```sh
windows-mcp serve --transport streamable-http --host 0.0.0.0 --port 7777 --allow-insecure-remote
```

mcp 配置

```sh
windows-auto
url 是 http://xx.xx.xx.xx:7777/mcp
```
