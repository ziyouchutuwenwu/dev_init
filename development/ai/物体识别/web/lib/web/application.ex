def start(_type, _args) do
    children = [
      ......
      Web.Plc.Channel.Registry,
      Web.Plc.Channel.DynamicSupervisor,
      Web.Plc.Boot,
      ......
    ]
    ......
  end
