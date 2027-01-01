defmodule Web.Orm.Query.PlcDevices do
  import Ecto.Query, warn: false
  alias Web.Repo
  alias Web.Orm.Entity.PlcDevice

  def list_devices do
    PlcDevice
    |> order_by([d], asc: d.operation_id, asc: d.id)
    |> Repo.all()
  end

  def list_enabled_devices do
    PlcDevice
    |> where([d], d.enabled == true)
    |> order_by([d], asc: d.operation_id, asc: d.id)
    |> Repo.all()
  end

  def get_device_by_operation_id(operation_id) when is_binary(operation_id) do
    Repo.get_by(PlcDevice, operation_id: String.trim(operation_id))
  end

  def get_device_by_operation_id(_), do: nil

  def get_device(id) when is_integer(id), do: Repo.get(PlcDevice, id)
  def get_device(_), do: nil

  def create_device(attrs) when is_map(attrs) do
    %PlcDevice{}
    |> PlcDevice.changeset(normalize_attrs(attrs))
    |> Repo.insert()
  end

  def update_device(%PlcDevice{} = device, attrs) when is_map(attrs) do
    device
    |> PlcDevice.changeset(normalize_attrs(attrs))
    |> Repo.update()
  end

  def upsert_device(attrs) when is_map(attrs) do
    norm = normalize_attrs(attrs)
    operation_id = Map.get(norm, :operation_id) || Map.get(norm, "operation_id")

    case get_device_by_operation_id(to_string(operation_id || "")) do
      nil -> create_device(norm)
      existing -> update_device(existing, norm)
    end
  end

  def delete_device(%PlcDevice{} = device) do
    Repo.delete(device)
  end

  def delete_device_by_operation_id(operation_id) when is_binary(operation_id) do
    case get_device_by_operation_id(operation_id) do
      nil -> {:ok, nil}
      device -> Repo.delete(device)
    end
  end

  def toggle_enabled(operation_id, enabled) when is_binary(operation_id) and is_boolean(enabled) do
    case get_device_by_operation_id(operation_id) do
      nil -> {:error, :not_found}
      device -> update_device(device, %{enabled: enabled})
    end
  end

  def decode_conn_config(%PlcDevice{conn_config: cfg}), do: decode_conn_config(cfg)
  def decode_conn_config(cfg) when is_map(cfg), do: cfg

  def decode_conn_config(cfg) when is_binary(cfg) do
    case Jason.decode(cfg) do
      {:ok, map} when is_map(map) -> map
      _ -> %{}
    end
  end

  def decode_conn_config(_), do: %{}

  def to_worker_config(%PlcDevice{} = device) do
    device
    |> decode_conn_config()
    |> Map.put("operation_id", device.operation_id)
    |> Map.put("name", device.name)
    |> Map.put("protocol", device.protocol)
    |> Map.put("enabled", device.enabled)
    |> Map.put("min_interval_ms", device.min_interval_ms || 0)
  end

  defp normalize_attrs(attrs) do
    conn_config =
      case Map.get(attrs, :conn_config, Map.get(attrs, "conn_config")) do
        map when is_map(map) -> Jason.encode!(map)
        str when is_binary(str) and str != "" -> str
        _ -> "{}"
      end

    operation_id =
      Map.get(attrs, :operation_id) ||
        Map.get(attrs, "operation_id") ||
        Map.get(attrs, :plc_id) ||
        Map.get(attrs, "plc_id")

    name = Map.get(attrs, :name, Map.get(attrs, "name"))
    protocol = Map.get(attrs, :protocol, Map.get(attrs, "protocol"))
    enabled = Map.get(attrs, :enabled, Map.get(attrs, "enabled"))
    min_interval_ms = Map.get(attrs, :min_interval_ms, Map.get(attrs, "min_interval_ms"))

    %{}
    |> maybe_put(:operation_id, operation_id, &String.trim(to_string(&1)))
    |> maybe_put(:name, name, &String.trim(to_string(&1)))
    |> maybe_put(:protocol, protocol, &String.trim(to_string(&1)))
    |> maybe_put(:enabled, enabled, &(&1 not in [false, "false", 0, "0", nil, ""]))
    |> maybe_put(:min_interval_ms, min_interval_ms, &parse_non_neg_int(&1, 500))
    |> Map.put(:conn_config, conn_config)
  end

  defp parse_non_neg_int(val, _default) when is_integer(val), do: max(0, val)

  defp parse_non_neg_int(val, default) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {n, _} -> max(0, n)
      _ -> default
    end
  end

  defp parse_non_neg_int(_, default), do: default

  defp maybe_put(map, _key, nil, _fun), do: map
  defp maybe_put(map, key, val, fun), do: Map.put(map, key, fun.(val))
end
