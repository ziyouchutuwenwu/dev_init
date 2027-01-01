defmodule Web.Plc do
  require Logger

  alias Web.Orm.Entity.PlcDevice
  alias Web.Orm.Query.PlcDevices

  # ---- Legacy stream-based notify (kept for backwards compatibility) ----

  def notify_async(%{plc_config: plc_config} = stream) do
    stream_id = Map.get(stream, :stream_id) || "unknown"
    notify_async(plc_config, stream_id)
  end

  def notify_async(config), do: notify_async(config, "unknown")

  def notify_async(nil, _stream_id), do: :ok
  def notify_async("", _stream_id), do: :ok

  def notify_async(config, stream_id) do
    case decode_config(config) do
      {:ok, map} ->
        if enabled?(map) do
          case Web.Plc.Channel.Worker.get_worker_pid(stream_id) do
            pid when is_pid(pid) ->
              Web.Plc.Channel.Worker.notify(pid)

            nil ->
              Logger.warning("[plc] 通道 [#{stream_id}] PLC Worker 未运行（可能未启用或已熔断），跳过写入")
          end
        end

      {:error, reason} ->
        Logger.error("[plc] 通道 [#{stream_id}] PLC 配置解析失败: #{inspect(reason)}")
    end

    :ok
  end

  # ---- New plc_id device pool dynamic write API ----

  def write_async(operation_id, params) when is_binary(operation_id) and is_map(params) do
    case Web.Plc.Channel.Worker.get_worker_pid(operation_id) do
      pid when is_pid(pid) ->
        Web.Plc.Channel.Worker.write(pid, params)
        :ok

      nil ->
        Logger.warning("[plc] 操作 [#{operation_id}] Worker 未运行，跳过动态写入")
        {:error, :worker_not_running}
    end
  end

  def test_write(operation_id, params) when is_binary(operation_id) and is_map(params) do
    case Web.Plc.Channel.Worker.get_worker_pid(operation_id) do
      pid when is_pid(pid) ->
        Web.Plc.Channel.Worker.write_sync(pid, params)

      nil ->
        {:error, :worker_not_running}
    end
  end

  def device_status(operation_id) when is_binary(operation_id) do
    case Web.Plc.Channel.Worker.get_worker_pid(operation_id) do
      pid when is_pid(pid) ->
        Web.Plc.Channel.Worker.status(pid)

      nil ->
        %{operation_id: operation_id, status: :disconnected, last_error: nil, last_write_at: nil}
    end
  end

  def start_device(%PlcDevice{} = device) do
    if device.enabled do
      config = PlcDevices.to_worker_config(device)
      start_worker(device.operation_id, config)
    else
      :ok
    end
  end

  def stop_device(operation_id) when is_binary(operation_id) do
    stop_channel(operation_id)
  end

  def reload_device(%PlcDevice{} = device) do
    stop_device(device.operation_id)
    start_device(device)
  end

  def sync_devices(devices) when is_list(devices) do
    if Process.whereis(Web.Plc.Channel.Registry) && Process.whereis(Web.Plc.Channel.DynamicSupervisor) do
      Enum.each(devices, fn
        %PlcDevice{enabled: true} = d ->
          reload_device(d)

        %PlcDevice{operation_id: operation_id} ->
          stop_device(operation_id)

        _ ->
          :ok
      end)
    end

    :ok
  end

  def start_channel(%{stream_id: stream_id} = stream) do
    if Map.get(stream, :enabled, true) do
      case decode_config(Map.get(stream, :plc_config) || Map.get(stream, :plc)) do
        {:ok, map} ->
          if enabled?(map) do
            start_worker(stream_id, map)
          else
            :ok
          end

        {:error, _} ->
          :ok
      end
    else
      :ok
    end
  end

  defp start_worker(id, config) do
    case Web.Plc.Channel.WorkerSupervisor.get_supervisor_pid(id) do
      pid when is_pid(pid) ->
        {:ok, pid}

      nil ->
        Web.Plc.Channel.DynamicSupervisor.start_channel(id, config)
    end
  end

  def stop_channel(id) when is_binary(id) do
    case Web.Plc.Channel.WorkerSupervisor.get_supervisor_pid(id) do
      pid when is_pid(pid) ->
        Web.Plc.Channel.DynamicSupervisor.stop_channel(pid)

      nil ->
        :ok
    end
  end

  def reload_channel(%{stream_id: stream_id} = stream) do
    stop_channel(stream_id)
    start_channel(stream)
  end

  def sync_channels(streams) when is_list(streams) do
    if Process.whereis(Web.Plc.Channel.Registry) && Process.whereis(Web.Plc.Channel.DynamicSupervisor) do
      device_ids =
        try do
          PlcDevices.list_enabled_devices() |> Enum.map(& &1.operation_id) |> MapSet.new()
        rescue
          _ -> MapSet.new()
        end

      running_ids = Web.Plc.Channel.Registry.running_supervisor_ids()

      running_ids
      |> Enum.reject(&MapSet.member?(device_ids, &1))
      |> Enum.each(&stop_channel/1)

      Enum.each(streams, &start_channel/1)
    end

    :ok
  end

  def connect(config) when is_map(config) do
    case to_string(get_field(config, "protocol") || "") |> String.trim() do
      "s7" -> Web.Plc.S7.connect(config)
      "modbus_tcp" -> Web.Plc.Modbus.Tcp.connect(config)
      "modbus_rtu" -> Web.Plc.Modbus.Rtu.connect(config)
      "fins" -> Web.Plc.Fins.connect(config)
      "ethernet_ip" -> Web.Plc.EthernetIp.connect(config)
      other -> {:error, {:unsupported_protocol, other}}
    end
  end

  def write_connected(conn, config) when is_map(config) do
    case to_string(get_field(config, "protocol") || "") |> String.trim() do
      "s7" -> Web.Plc.S7.write(conn, config)
      "modbus_tcp" -> Web.Plc.Modbus.Tcp.write(conn, config)
      "modbus_rtu" -> Web.Plc.Modbus.Rtu.write(conn, config)
      "fins" -> Web.Plc.Fins.write(conn, config)
      "ethernet_ip" -> Web.Plc.EthernetIp.write(conn, config)
      other -> {:error, {:unsupported_protocol, other}}
    end
  end

  def disconnect("s7", conn), do: Web.Plc.S7.disconnect(conn)
  def disconnect("modbus_tcp", conn), do: Web.Plc.Modbus.Tcp.disconnect(conn)
  def disconnect("modbus_rtu", conn), do: Web.Plc.Modbus.Rtu.disconnect(conn)
  def disconnect("fins", conn), do: Web.Plc.Fins.disconnect(conn)
  def disconnect("ethernet_ip", conn), do: Web.Plc.EthernetIp.disconnect(conn)
  def disconnect(_, _), do: :ok

  def write(config) when is_binary(config) do
    with {:ok, map} <- decode_config(config) do
      write(map)
    end
  end

  def write(config) when is_map(config) do
    if enabled?(config) do
      case to_string(get_field(config, "protocol") || "") |> String.trim() do
        "s7" -> Web.Plc.S7.write(config)
        "modbus_tcp" -> Web.Plc.Modbus.Tcp.write(config)
        "modbus_rtu" -> Web.Plc.Modbus.Rtu.write(config)
        "fins" -> Web.Plc.Fins.write(config)
        "ethernet_ip" -> Web.Plc.EthernetIp.write(config)
        other -> {:error, {:unsupported_protocol, other}}
      end
    else
      {:ok, :disabled}
    end
  end

  def write(_), do: {:error, :invalid_config}

  def decode_config(config) when is_map(config), do: {:ok, config}

  def decode_config(config) when is_binary(config) do
    trimmed = String.trim(config)

    if trimmed == "" do
      {:error, :empty_config}
    else
      case Jason.decode(trimmed) do
        {:ok, map} when is_map(map) -> {:ok, map}
        {:ok, _} -> {:error, :invalid_config}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  def decode_config(_), do: {:error, :invalid_config}

  def enabled?(config) when is_map(config) do
    get_field(config, "enabled") in [true, "true", 1, "1"]
  end

  def get_field(map, key) when is_map(map) and is_binary(key) do
    case Map.fetch(map, key) do
      {:ok, val} -> val
      :error -> Map.get(map, String.to_atom(key))
    end
  rescue
    ArgumentError -> Map.get(map, key)
  end

  def parse_ipv4(ip) when is_tuple(ip) and tuple_size(ip) == 4, do: {:ok, ip}

  def parse_ipv4(ip) when is_binary(ip) do
    case ip |> String.trim() |> String.to_charlist() |> :inet.parse_ipv4_address() do
      {:ok, tuple} -> {:ok, tuple}
      {:error, _} -> {:error, {:invalid_ip, ip}}
    end
  end

  def parse_ipv4(other), do: {:error, {:invalid_ip, other}}

  def parse_int(val) when is_integer(val), do: {:ok, val}

  def parse_int(val) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {n, ""} -> {:ok, n}
      _ -> {:error, {:invalid_integer, val}}
    end
  end

  def parse_int(other), do: {:error, {:invalid_integer, other}}

  def parse_number(val) when is_float(val), do: {:ok, val}
  def parse_number(val) when is_integer(val), do: {:ok, val * 1.0}

  def parse_number(val) when is_binary(val) do
    case Float.parse(String.trim(val)) do
      {f, ""} -> {:ok, f}
      _ -> {:error, {:invalid_number, val}}
    end
  end

  def parse_number(other), do: {:error, {:invalid_number, other}}

  def parse_int_list(val) when is_integer(val), do: {:ok, val}

  def parse_int_list(val) when is_list(val) do
    Enum.reduce_while(val, {:ok, []}, fn item, {:ok, acc} ->
      case parse_int(item) do
        {:ok, n} -> {:cont, {:ok, acc ++ [n]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  def parse_int_list(val) when is_binary(val) do
    parts =
      val
      |> String.split(~r/[\s,]+/, trim: true)

    case parts do
      [] ->
        {:error, :empty_write_value}

      [single] ->
        parse_int(single)

      many ->
        parse_int_list(many)
    end
  end

  def parse_int_list(other), do: {:error, {:invalid_write_value, other}}
end
