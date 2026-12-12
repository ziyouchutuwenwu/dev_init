# 在 Web.Application.start/2 的 children = [...] 中新增（位于 WebWeb.Endpoint 之前）：
Web.Plc.Channel.Registry,
Web.Plc.Channel.DynamicSupervisor,
Web.Plc.Boot,
