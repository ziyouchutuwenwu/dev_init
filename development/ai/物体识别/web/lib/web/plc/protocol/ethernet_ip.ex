defmodule Web.Plc.EthernetIp do
  alias Eipex.Scanner
  alias Eipex.Scanner.Logix
  alias Web.Plc

  def connect(config) do
    with {:ok, ip} <- Plc.parse_ipv4(Plc.get_field(config, "ip")),
         {:ok, port} <- Plc.parse_int(Plc.get_field(config, "port")),
         {:ok, route_path} <- parse_route_path(Plc.get_field(config, "route_path")),
         :ok <- probe_tcp(ip, port) do
      Scanner.start_link(
        host: ip,
        port: port,
        route_path: route_path,
        timeout: 2000
      )
    end
  end

  defp probe_tcp(ip, port) do
    case :gen_tcp.connect(ip, port, [:binary, active: false], 1000) do
      {:ok, sock} ->
        :gen_tcp.close(sock)
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  def write(scanner, config) when is_pid(scanner) do
    with {:ok, tag_name} <- require_tag_name(Plc.get_field(config, "tag_name")),
         {:ok, data_type} <- parse_data_type(Plc.get_field(config, "data_type")),
         {:ok, value} <- parse_typed_value(data_type, Plc.get_field(config, "write_value")) do
      Logix.write(scanner, tag_name, value, type: data_type)
    end
  end

  def disconnect(scanner) when is_pid(scanner) do
    if Process.alive?(scanner) do
      try do
        Scanner.close(scanner)
      catch
        _, _ -> :ok
      end
    end

    :ok
  end

  def disconnect(_), do: :ok

  def write(config) do
    with {:ok, scanner} <- connect(config) do
      try do
        write(scanner, config)
      after
        disconnect(scanner)
      end
    end
  end

  defp parse_route_path(nil), do: {:ok, :none}

  defp parse_route_path(path) when is_binary(path) do
    trimmed = String.trim(path)

    if trimmed == "" do
      {:ok, :none}
    else
      parts = String.split(trimmed, ~r/[\s,]+/, trim: true)

      with {:ok, ints} <- parse_int_pairs(parts) do
        segments =
          ints
          |> Enum.chunk_every(2)
          |> Enum.map(fn [port_num, addr] -> {:port, port_num, addr} end)

        {:ok, segments}
      end
    end
  end

  defp parse_route_path(other), do: {:error, {:invalid_route_path, other}}

  defp parse_int_pairs(parts) when rem(length(parts), 2) != 0 do
    {:error, {:invalid_route_path, Enum.join(parts, ",")}}
  end

  defp parse_int_pairs(parts) do
    Enum.reduce_while(parts, {:ok, []}, fn p, {:ok, acc} ->
      case Plc.parse_int(p) do
        {:ok, n} -> {:cont, {:ok, acc ++ [n]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp parse_data_type("dint"), do: {:ok, :dint}
  defp parse_data_type("int"), do: {:ok, :int}
  defp parse_data_type("sint"), do: {:ok, :sint}
  defp parse_data_type("real"), do: {:ok, :real}
  defp parse_data_type("bool"), do: {:ok, :bool}
  defp parse_data_type(other), do: {:error, {:unsupported_data_type, other}}

  defp parse_typed_value(:real, val), do: Plc.parse_number(val)

  defp parse_typed_value(:bool, val) when is_boolean(val), do: {:ok, val}

  defp parse_typed_value(:bool, val) when is_binary(val) do
    case String.downcase(String.trim(val)) do
      v when v in ["true", "1"] -> {:ok, true}
      v when v in ["false", "0"] -> {:ok, false}
      _ -> {:error, {:invalid_bool, val}}
    end
  end

  defp parse_typed_value(:bool, 1), do: {:ok, true}
  defp parse_typed_value(:bool, 0), do: {:ok, false}
  defp parse_typed_value(:bool, other), do: {:error, {:invalid_bool, other}}

  defp parse_typed_value(type, val) when type in [:dint, :int, :sint] do
    Plc.parse_int(val)
  end

  defp require_tag_name(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: {:error, :invalid_tag_name}, else: {:ok, trimmed}
  end

  defp require_tag_name(other), do: {:error, {:invalid_tag_name, other}}
end
