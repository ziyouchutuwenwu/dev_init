# dnsdist

## 说明

性能最高

## 配置

/etc/dnsdist/dnsdist.conf

```lua
setLocal('127.0.0.1:53')

dofile('/etc/dnsdist/conf.d/tailscale.lua')
dofile('/etc/dnsdist/conf.d/demo.lua')

-- 兜底
dofile('/etc/dnsdist/conf.d/default.lua')
```

/etc/dnsdist/conf.d/tailscale.lua

```lua
newServer({ address = '100.100.100.100', pool = 'tailscale', healthCheckMode = 'up' })
addAction(
  AndRule({
    DSTPortRule(53),
    SuffixMatchNodeRule('ts.net.')
  }),
  PoolAction('tailscale')
)
```

/etc/dnsdist/conf.d/demo.lua

```lua
newServer({ address = '192.168.9.253', pool = 'demo', healthCheckMode = 'up' })
addAction(
  AndRule({
      DSTPortRule(53),
      SuffixMatchNodeRule({
          'aaa.com.',
          'bbb.com.',
      }),
  }),
  PoolAction('demo')
)
```

/etc/dnsdist/conf.d/default.lua

```lua
-- 不写 pool，就是默认
newServer({
    address = '223.5.5.5:853',
    tls = 'openssl',
    subjectName = 'dns.alidns.com',
    validateCertificates = true,
})

newServer({
    address = '223.6.6.6:853',
    tls = 'openssl',
    subjectName = 'dns.alidns.com',
    validateCertificates = true,
})

cache = newPacketCache(10000, { maxTTL = 300 })
getPool(''):setCache(cache)
```
