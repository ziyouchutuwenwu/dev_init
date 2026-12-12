defmodule Web.Plc.Boot do
  use Task, restart: :transient
  require Logger

  def start_link(_arg) do
    Task.start_link(__MODULE__, :run, [])
  end

  def run do
    if Application.get_env(:web, :plc_auto_start, true) do
      Web.Orm.Query.Streams.list_enabled_streams()
      |> Web.Plc.sync_channels()
    end

    :ok
  rescue
    e ->
      Logger.error("[plc] 启动引导加载 PLC 通道失败: #{Exception.format(:error, e, __STACKTRACE__)}")
      :ok
  end
end
