defmodule Web.Plc.Channel.Worker do
  use GenServer
  require Logger

  @reconnect_interval_ms 2_000

  def start_link(%{stream_id: id} = opts) do
    GenServer.start_link(__MODULE__, opts, name: registry_name(id))
  end

  def start_link(%{operation_id: id} = opts) do
    GenServer.start_link(__MODULE__, Map.put(opts, :stream_id, id), name: registry_name(id))
  end

  def get_worker_pid(id) do
    Web.Plc.Channel.Registry.lookup_pid({:worker, id})
  end

  defp registry_name(id) do
    Web.Plc.Channel.Registry.via({:worker, id})
  end

  def notify(pid) when is_pid(pid) do
    GenServer.cast(pid, :notify)
  end

  @doc """
  Async dynamic write serialized through this Worker's mailbox.
  `params` can include protocol-specific write fields such as:
  - s7: `db_number`, `start`, `data_type`, `write_value` (or `value`)
  - modbus_tcp / modbus_rtu: `slave_id`, `target_type`, `address`, `write_value` (or `value`)
  - fins: `address`, `data_type`, `write_value` (or `value`)
  - ethernet_ip: `tag_name`, `data_type`, `write_value` (or `value`)
  """
  def write(pid, params) when is_pid(pid) and is_map(params) do
    GenServer.cast(pid, {:write, params})
  end

  @doc """
  Synchronous dynamic write for single-point test writes from the UI.
  """
  def write_sync(pid, params, timeout \\ 5_000) when is_pid(pid) and is_map(params) do
    GenServer.call(pid, {:write_sync, params}, timeout)
  end

  def status(pid, timeout \\ 1_000) when is_pid(pid) do
    GenServer.call(pid, :status, timeout)
  catch
    :exit, _ -> %{status: :disconnected, last_error: "worker_unavailable", last_write_at: nil}
  end

  @impl true
  def init(%{stream_id: id, plc_config: config}) do
    protocol = config |> Web.Plc.get_field("protocol") |> to_string() |> String.trim()
    min_interval_ms = parse_min_interval(Web.Plc.get_field(config, "min_interval_ms"))

    state = %{
      stream_id: id,
      operation_id: id,
      config: config,
      protocol: protocol,
      conn: nil,
      conn_ref: nil,
      reconnect_ref: nil,
      status: :connecting,
      last_error: nil,
      last_write_at: nil,
      last_write_mono_ms: nil,
      min_interval_ms: min_interval_ms
    }

    broadcast_status(state)
    {:ok, state, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state) do
    {:noreply, do_connect(state)}
  end

  @impl true
  def handle_call(:status, _from, state) do
    {:reply,
     %{
       operation_id: state.operation_id,
       protocol: state.protocol,
       status: state.status,
       last_error: state.last_error,
       last_write_at: state.last_write_at
     }, state}
  end

  @impl true
  def handle_call({:write_sync, _params}, _from, %{conn: nil} = state) do
    {:reply, {:error, :not_connected}, state}
  end

  def handle_call({:write_sync, params}, _from, state) do
    merged = merge_write_config(state.config, params)

    case do_write(state, merged) do
      {:ok, new_state} ->
        {:reply, :ok, new_state}

      {:stop, reason, new_state} ->
        {:stop, reason, {:error, reason}, new_state}
    end
  end

  @impl true
  def handle_cast(:notify, %{conn: nil} = state) do
    Logger.warning("[plc] 操作 [#{state.operation_id}] 尚未连接，跳过写入 (#{state.protocol})")
    {:noreply, state}
  end

  def handle_cast(:notify, state) do
    if within_min_interval?(state) do
      Logger.debug("[plc] 操作 [#{state.operation_id}] 处于最小间隔 #{state.min_interval_ms}ms 内，跳过重复写入")
      {:noreply, state}
    else
      case do_write(state, state.config) do
        {:ok, new_state} -> {:noreply, new_state}
        {:stop, reason, new_state} -> {:stop, reason, new_state}
      end
    end
  end

  def handle_cast({:write, _params}, %{conn: nil} = state) do
    Logger.warning("[plc] 操作 [#{state.operation_id}] 尚未连接，跳过动态写入 (#{state.protocol})")
    {:noreply, state}
  end

  def handle_cast({:write, params}, state) do
    if within_min_interval?(state) do
      Logger.debug("[plc] 操作 [#{state.operation_id}] 处于最小间隔 #{state.min_interval_ms}ms 内，跳过重复写入")
      {:noreply, state}
    else
      merged = merge_write_config(state.config, params)

      case do_write(state, merged) do
        {:ok, new_state} -> {:noreply, new_state}
        {:stop, reason, new_state} -> {:stop, reason, new_state}
      end
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, pid, reason}, %{conn: pid, conn_ref: ref} = state) do
    Logger.warning("[plc] 操作 [#{state.operation_id}] PLC 连接已断开 (#{state.protocol}): #{inspect(reason)}，触发重连")
    new_state = %{state | conn: nil, conn_ref: nil, status: :disconnected, last_error: inspect(reason)}
    broadcast_status(new_state)
    {:stop, :connection_lost, new_state}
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

  defp do_write(%{conn: conn} = state, write_config) do
    write_result =
      try do
        Web.Plc.write_connected(conn, write_config)
      catch
        :exit, reason -> {:error, {:exit, reason}}
      end

    case write_result do
      :ok ->
        Logger.info("[plc] 操作 [#{state.operation_id}] PLC 写入成功 (#{state.protocol})")
        now = DateTime.utc_now() |> DateTime.truncate(:second)
        mono = System.monotonic_time(:millisecond)
        new_state = %{state | last_write_at: now, last_write_mono_ms: mono, last_error: nil}
        broadcast_status(new_state)
        {:ok, new_state}

      {:ok, _} ->
        Logger.info("[plc] 操作 [#{state.operation_id}] PLC 写入成功 (#{state.protocol})")
        now = DateTime.utc_now() |> DateTime.truncate(:second)
        mono = System.monotonic_time(:millisecond)
        new_state = %{state | last_write_at: now, last_write_mono_ms: mono, last_error: nil}
        broadcast_status(new_state)
        {:ok, new_state}

      {:error, reason} ->
        Logger.error("[plc] 操作 [#{state.operation_id}] PLC 写入失败 (#{state.protocol}): #{inspect(reason)}，触发重连")
        demonitor_conn(state.conn_ref)
        Web.Plc.disconnect(state.protocol, conn)
        new_state = %{state | conn: nil, conn_ref: nil, status: :disconnected, last_error: inspect(reason)}
        broadcast_status(new_state)
        {:stop, :write_failed, new_state}
    end
  end

  defp merge_write_config(base_config, params) when is_map(base_config) and is_map(params) do
    normalized_params =
      params
      |> Enum.reduce(%{}, fn {k, v}, acc ->
        key = to_string(k)
        # Accept `value` as alias for `write_value`
        cond do
          key == "value" and not is_nil(v) -> Map.put(acc, "write_value", v)
          is_nil(v) or v == "" -> acc
          true -> Map.put(acc, key, v)
        end
      end)

    base_config
    |> Enum.reduce(%{}, fn {k, v}, acc -> Map.put(acc, to_string(k), v) end)
    |> Map.merge(normalized_params)
  end

  defp do_connect(state) do
    cancel_reconnect(state.reconnect_ref)
    demonitor_conn(state.conn_ref)

    case Web.Plc.connect(state.config) do
      {:ok, conn} ->
        Logger.info("[plc] 操作 [#{state.operation_id}] PLC 连接成功 (#{state.protocol})")
        conn_ref = if is_pid(conn), do: Process.monitor(conn), else: nil
        new_state = %{state | conn: conn, conn_ref: conn_ref, reconnect_ref: nil, status: :connected, last_error: nil}
        broadcast_status(new_state)
        new_state

      {:error, reason} ->
        Logger.warning("[plc] 操作 [#{state.operation_id}] PLC 连接失败 (#{state.protocol}): #{inspect(reason)}，2s 后重试")
        new_state = %{state | conn: nil, conn_ref: nil, reconnect_ref: nil, status: :disconnected, last_error: inspect(reason)}
        broadcast_status(new_state)
        schedule_reconnect(new_state)
    end
  end

  defp broadcast_status(state) do
    if Process.whereis(Web.PubSub) do
      Phoenix.PubSub.broadcast(Web.PubSub, "plc_status", {
        :plc_status,
        %{
          operation_id: state.operation_id,
          protocol: state.protocol,
          status: state.status,
          last_error: state.last_error,
          last_write_at: state.last_write_at
        }
      })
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

  defp within_min_interval?(%{min_interval_ms: min_ms}) when not is_integer(min_ms) or min_ms <= 0, do: false
  defp within_min_interval?(%{last_write_mono_ms: nil}), do: false

  defp within_min_interval?(%{min_interval_ms: min_ms, last_write_mono_ms: last_ms}) do
    System.monotonic_time(:millisecond) - last_ms < min_ms
  end

  defp parse_min_interval(n) when is_integer(n), do: max(0, n)

  defp parse_min_interval(s) when is_binary(s) do
    case Integer.parse(String.trim(s)) do
      {n, _} -> max(0, n)
      _ -> 0
    end
  end

  defp parse_min_interval(_), do: 0
end
