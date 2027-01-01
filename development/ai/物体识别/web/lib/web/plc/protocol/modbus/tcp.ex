defmodule Web.Plc.Modbus.Tcp do
  alias Modbux.Tcp.Client
  alias Web.Plc

  def connect(config) do
    with {:ok, ip} <- Plc.parse_ipv4(Plc.get_field(config, "ip")),
         {:ok, port} <- Plc.parse_int(Plc.get_field(config, "port")),
         {:ok, pid} <- Client.start_link(ip: ip, tcp_port: port, timeout: 2000, active: false) do
      case Client.connect(pid) do
        :ok ->
          {:ok, pid}

        {:error, _} = err ->
          disconnect(pid)
          err
      end
    end
  end

  def write(pid, config) when is_pid(pid) do
    with {:ok, slave_id} <- Plc.parse_int(Plc.get_field(config, "slave_id")),
         {:ok, address} <- Plc.parse_int(Plc.get_field(config, "address")),
         {:ok, values} <- Plc.parse_int_list(Plc.get_field(config, "write_value")),
         {:ok, cmd} <- build_command(Plc.get_field(config, "target_type"), slave_id, address, values),
         :ok <- Client.request(pid, cmd) do
      Client.confirmation(pid)
    end
  end

  def disconnect(pid) when is_pid(pid) do
    if Process.alive?(pid) do
      try do
        Client.close(pid)
        Client.stop(pid)
      catch
        _, _ -> :ok
      end
    end

    :ok
  end

  def disconnect(_), do: :ok

  def write(config) do
    with {:ok, pid} <- connect(config) do
      try do
        write(pid, config)
      after
        disconnect(pid)
      end
    end
  end

  defp build_command("holding_register", slave_id, address, values) do
    {:ok, {:phr, slave_id, address, values}}
  end

  defp build_command("coil", slave_id, address, values) do
    {:ok, {:fc, slave_id, address, normalize_coils(values)}}
  end

  defp build_command(other, _slave_id, _address, _values) do
    {:error, {:unsupported_target_type, other}}
  end

  defp normalize_coils(values) when is_list(values) do
    Enum.map(values, fn v -> if v == 0, do: 0, else: 1 end)
  end

  defp normalize_coils(value) when is_integer(value) do
    if value == 0, do: 0, else: 1
  end
end
