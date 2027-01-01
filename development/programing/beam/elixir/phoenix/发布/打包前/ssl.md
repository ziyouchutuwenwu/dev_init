# ssl

## 说明

一般不需要

## 配置

### 关闭

prod.exs

```elixir
# 以下注掉
config :web_demo, WebDemoWeb.Endpoint,
  force_ssl: [
    rewrite_on: [:x_forwarded_proto],
    exclude: [
      # paths: ["/health"],
      hosts: ["localhost", "127.0.0.1"]
    ]
  ]
```

### http

runtime.exs

```elixir
......
host = System.get_env("PHX_HOST") || "example.com"
port = String.to_integer(System.get_env("PORT", "4000"))

config :web_demo, WebDemoWeb.Endpoint,
  # 改这里
  url: [host: host, port: port, scheme: "http"],
  # 服务监听地址
  http: [
    ip: {0, 0, 0, 0, 0, 0, 0, 0},
    port: port
  ],
  secret_key_base: secret_key_base
```
