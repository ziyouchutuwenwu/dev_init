defmodule Web.Plc.Channel.Worker do
  use GenServer
  require Logger

  @reconnect_interval_ms 2_000

  def start_link(%{stream_id: stream_id} = opts) do
    GenServer.start_link(__MODULE__, opts, name: registry_name(stream_id))
  end

  def get_worker_pid(stream_id) do
    Web.Plc.Channel.Registry.lookup_pid({:worker, stream_id})
  end

  defp registry_name(stream_id) do
    Web.Plc.Channel.Registry.via({:worker, stream_id})
  end

  def notify(pid) when is_pid(pid) do
    GenServer.cast(pid, :notify)
  end

  @impl true
  def init(%{stream_id: stream_id, plc_config: config}) do
    protocol = config |> Web.Plc.get_field("protocol") |> to_string() |> String.trim()

    state = %{
      stream_id: stream_id,
      config: config,
      protocol: protocol,
      conn: nil,
      conn_ref: nil,
      reconnect_ref: nil
    }

    {:ok, state, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state) do
    {:noreply, do_connect(state)}
  end

  @impl true
  def handle_cast(:notify, %{conn: nil} = state) do
    Logger.warning("[plc] 通道 [#{state.stream_id}] PLC 尚未连接，跳过写入 (#{state.protocol})")
    {:noreply, state}
  end

  def handle_cast(:notify, %{conn: conn} = state) do
    write_result =
      try do
        Web.Plc.write_connected(conn, state.config)
      catch
        :exit, reason -> {:error, {:exit, reason}}
      end

    case write_result do
      :ok ->
        Logger.info("[plc] 通道 [#{state.stream_id}] PLC 写入成功 (#{state.protocol})")
        {:noreply, state}

      {:ok, _} ->
        Logger.info("[plc] 通道 [#{state.stream_id}] PLC 写入成功 (#{state.protocol})")
        {:noreply, state}

      {:error, reason} ->
        Logger.error("[plc] 通道 [#{state.stream_id}] PLC 写入失败 (#{state.protocol}): #{inspect(reason)}，触发重连")
        demonitor_conn(state.conn_ref)
        Web.Plc.disconnect(state.protocol, conn)
        {:stop, :write_failed, %{state | conn: nil, conn_ref: nil}}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, pid, reason}, %{conn: pid, conn_ref: ref} = state) do
    Logger.warning("[plc] 通道 [#{state.stream_id}] PLC 连接已断开 (#{state.protocol}): #{inspect(reason)}，触发重连")
    {:stop, :connection_lost, %{state | conn: nil, conn_ref: nil}}
  end

  def handle_info({:DOWN, _ref, :process, _pid, _reason}, state) do
    {:noreply, state}
  end

  def handle_info(:reconnect, %{conn: nil} = state) do
    {:noreply, do_connect(%{state | reconnect_ref: nil})}
  end

  def handle_info(:reconnect, state) do
    {:noreply, %{state | reconnect_ref: nil}}
  end

  @impl true
  def terminate(_reason, %{conn: nil}), do: :ok

  def terminate(_reason, %{conn: conn, conn_ref: conn_ref, protocol: protocol}) do
    demonitor_conn(conn_ref)
    Web.Plc.disconnect(protocol, conn)
    :ok
  end

  defp do_connect(state) do
    cancel_reconnect(state.reconnect_ref)
    demonitor_conn(state.conn_ref)

    case Web.Plc.connect(state.config) do
      {:ok, conn} ->
        Logger.info("[plc] 通道 [#{state.stream_id}] PLC 长连接成功 (#{state.protocol})")
        conn_ref = if is_pid(conn), do: Process.monitor(conn), else: nil
        %{state | conn: conn, conn_ref: conn_ref, reconnect_ref: nil}

      {:error, reason} ->
        Logger.warning("[plc] 通道 [#{state.stream_id}] PLC 连接失败 (#{state.protocol}): #{inspect(reason)}，2s 后重试")
        schedule_reconnect(%{state | conn: nil, conn_ref: nil, reconnect_ref: nil})
    end
  end

  defp demonitor_conn(nil), do: :ok
  defp demonitor_conn(ref), do: Process.demonitor(ref, [:flush])

  defp schedule_reconnect(state) do
    cancel_reconnect(state.reconnect_ref)
    ref = Process.send_after(self(), :reconnect, @reconnect_interval_ms)
    %{state | reconnect_ref: ref}
  end

  defp cancel_reconnect(nil), do: :ok
  defp cancel_reconnect(ref), do: Process.cancel_timer(ref)
end
