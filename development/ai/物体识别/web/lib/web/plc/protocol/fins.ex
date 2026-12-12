defmodule Web.Plc.Fins do
  alias Web.Plc

  def connect(config) do
    with {:ok, ip} <- Plc.parse_ipv4(Plc.get_field(config, "ip")),
         {:ok, port} <- Plc.parse_int(Plc.get_field(config, "port")),
         {:ok, transport} <- parse_transport(Plc.get_field(config, "transport")) do
      {client_mod, opts} =
        case transport do
          :udp -> {Finex.Udp.Client, [ip: ip, udp_port: port, timeout: 2000]}
          :tcp -> {Finex.Tcp.Client, [ip: ip, tcp_port: port, timeout: 2000]}
        end

      with {:ok, pid} <- client_mod.start_link(opts) do
        case client_mod.connect(pid) do
          :ok ->
            {:ok, {client_mod, pid}}

          {:error, _} = err ->
            disconnect({client_mod, pid})
            err
        end
      end
    end
  end

  def write({client_mod, pid}, config) when is_pid(pid) do
    with {:ok, address} <- require_address(Plc.get_field(config, "address")),
         {:ok, values} <- encode_values(Plc.get_field(config, "data_type"), Plc.get_field(config, "write_value")) do
      client_mod.write(pid, address, values)
    end
  end

  def disconnect({client_mod, pid}) when is_pid(pid) do
    if Process.alive?(pid) do
      try do
        client_mod.close(pid)
        client_mod.stop(pid)
      catch
        _, _ -> :ok
      end
    end

    :ok
  end

  def disconnect(_), do: :ok

  def write(config) do
    with {:ok, conn} <- connect(config) do
      try do
        write(conn, config)
      after
        disconnect(conn)
      end
    end
  end

  defp encode_values("word", val) do
    with {:ok, parsed} <- Plc.parse_int_list(val) do
      {:ok, List.wrap(parsed)}
    end
  end

  defp encode_values("bool", val) do
    with {:ok, parsed} <- Plc.parse_int_list(val) do
      {:ok, Enum.map(List.wrap(parsed), fn v -> if v == 0, do: 0, else: 1 end)}
    end
  end

  defp encode_values(other, _val), do: {:error, {:unsupported_data_type, other}}

  defp parse_transport("udp"), do: {:ok, :udp}
  defp parse_transport("tcp"), do: {:ok, :tcp}
  defp parse_transport(other), do: {:error, {:unsupported_transport, other}}

  defp require_address(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: {:error, :invalid_address}, else: {:ok, trimmed}
  end

  defp require_address(other), do: {:error, {:invalid_address, other}}
end
