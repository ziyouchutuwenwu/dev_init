defmodule Web.Plc.S7 do
  alias Web.Plc

  def connect(config) do
    with {:ok, ip} <- require_string(Plc.get_field(config, "ip"), :invalid_ip),
         {:ok, rack} <- Plc.parse_int(Plc.get_field(config, "rack")),
         {:ok, slot} <- Plc.parse_int(Plc.get_field(config, "slot")),
         {:ok, pid} <- Snapex7.Client.start_link() do
      case Snapex7.Client.connect_to(pid, ip: ip, rack: rack, slot: slot) do
        :ok ->
          {:ok, pid}

        {:error, _} = err ->
          disconnect(pid)
          err
      end
    end
  end

  def write(pid, config) when is_pid(pid) do
    with {:ok, db_number} <- Plc.parse_int(Plc.get_field(config, "db_number")),
         {:ok, start} <- Plc.parse_int(Plc.get_field(config, "start")),
         {:ok, data_type} <- require_string(Plc.get_field(config, "data_type"), :invalid_data_type),
         {:ok, data} <- encode_value(data_type, Plc.get_field(config, "write_value")) do
      Snapex7.Client.write_area(pid,
        area: :DB,
        word_len: :byte,
        start: start,
        amount: byte_size(data),
        db_number: db_number,
        data: data
      )
    end
  end

  def disconnect(pid) when is_pid(pid) do
    if Process.alive?(pid) do
      try do
        Snapex7.Client.disconnect(pid)
        Snapex7.Client.stop(pid)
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

  defp encode_value("byte", val) do
    with {:ok, n} <- Plc.parse_int(val) do
      if n >= 0 and n <= 255 do
        {:ok, <<n::unsigned-integer-size(8)>>}
      else
        {:error, {:value_out_of_range, :byte, n, 0..255}}
      end
    end
  end

  defp encode_value("word", val) do
    with {:ok, n} <- Plc.parse_int(val) do
      if n >= 0 and n <= 65_535 do
        {:ok, <<n::unsigned-integer-big-size(16)>>}
      else
        {:error, {:value_out_of_range, :word, n, 0..65_535}}
      end
    end
  end

  defp encode_value("dword", val) do
    with {:ok, n} <- Plc.parse_int(val) do
      if n >= 0 and n <= 4_294_967_295 do
        {:ok, <<n::unsigned-integer-big-size(32)>>}
      else
        {:error, {:value_out_of_range, :dword, n, 0..4_294_967_295}}
      end
    end
  end

  defp encode_value("real", val) do
    with {:ok, f} <- Plc.parse_number(val) do
      {:ok, <<f::float-big-size(32)>>}
    end
  end

  defp encode_value(other, _val), do: {:error, {:unsupported_data_type, other}}

  defp require_string(val, err) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: {:error, err}, else: {:ok, trimmed}
  end

  defp require_string(_, err), do: {:error, err}
end
