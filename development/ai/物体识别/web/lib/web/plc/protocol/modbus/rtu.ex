defmodule Web.Plc.Modbus.Rtu do
  alias Modbux.Rtu.Master
  alias Web.Plc

  def connect(config) do
    with {:ok, serial_port} <- require_serial_port(Plc.get_field(config, "serial_port")),
         {:ok, baudrate} <- Plc.parse_int(Plc.get_field(config, "baudrate")),
         {:ok, parity} <- parse_parity(Plc.get_field(config, "parity")) do
      Master.start_link(
        tty: serial_port,
        timeout: 2000,
        active: false,
        uart_opts: [speed: baudrate, parity: parity]
      )
    end
  end

  def write(pid, config) when is_pid(pid) do
    with {:ok, slave_id} <- Plc.parse_int(Plc.get_field(config, "slave_id")),
         {:ok, address} <- Plc.parse_int(Plc.get_field(config, "address")),
         {:ok, values} <- Plc.parse_int_list(Plc.get_field(config, "write_value")),
         {:ok, cmd} <- build_command(Plc.get_field(config, "target_type"), slave_id, address, values) do
      Master.request(pid, cmd)
    end
  end

  def disconnect(pid) when is_pid(pid) do
    if Process.alive?(pid) do
      try do
        Master.close(pid)
        Master.stop(pid)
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

  defp parse_parity(nil), do: {:ok, :none}
  defp parse_parity(""), do: {:ok, :none}
  defp parse_parity("none"), do: {:ok, :none}
  defp parse_parity("even"), do: {:ok, :even}
  defp parse_parity("odd"), do: {:ok, :odd}
  defp parse_parity(other), do: {:error, {:invalid_parity, other}}

  defp require_serial_port(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: {:error, :invalid_serial_port}, else: {:ok, trimmed}
  end

  defp require_serial_port(other), do: {:error, {:invalid_serial_port, other}}
end
