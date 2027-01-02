defmodule WebWeb.PlcLive do
  use WebWeb, :live_view

  alias Web.Orm.Entity.PlcDevice
  alias Web.Orm.Query.PlcDevices
  alias Web.Orm.Query.Settings

  @impl true
  def mount(params, session, socket) do
    params = if is_map(params), do: params, else: %{}
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Web.PubSub, "plc_status")
    end

    embedded? = session["embedded"] == true
    devices = PlcDevices.list_devices()
    statuses = Map.new(devices, fn d -> {d.operation_id, Web.Plc.device_status(d.operation_id)} end)

    {editing_id, form} =
      case params["edit"] do
        op_id when is_binary(op_id) and op_id != "" ->
          case PlcDevices.get_device_by_operation_id(op_id) do
            %PlcDevice{} = d -> {d.id, device_to_form(d)}
            _ -> {nil, default_form()}
          end

        _ ->
          {nil, default_form()}
      end

    return_to = safe_return_to(params["return_to"])

    socket =
      socket
      |> assign(:embedded, embedded?)
      |> assign(:page_title, "PLC")
      |> assign(:active_tab, :plc)
      |> assign(:ui_locked, Settings.ui_locked?())
      |> assign(:devices, devices)
      |> assign(:statuses, statuses)
      |> assign(:editing_id, editing_id)
      |> assign(:return_to, return_to)
      |> assign(:form, form)
      |> assign(:test_device, nil)
      |> assign(:test_params, default_test_params("s7"))
      |> assign(:test_result, nil)

    {:ok, socket}
  end

  @impl true
  def handle_event("new_device", _params, socket) do
    {:noreply,
     socket
     |> assign(:editing_id, :new)
     |> assign(:form, default_form())}
  end

  @impl true
  def handle_event("edit_device", %{"id" => id_str}, socket) do
    case Integer.parse(id_str) do
      {id, ""} ->
        case PlcDevices.get_device(id) do
          nil ->
            {:noreply, put_flash(socket, :error, "PLC 操作不存在")}

          device ->
            {:noreply,
             socket
             |> assign(:editing_id, device.id)
             |> assign(:form, device_to_form(device))}
        end

      _ ->
        {:noreply, socket}
    end
  end

  @impl true
  def handle_event("cancel_edit", _params, socket) do
    case socket.assigns[:return_to] do
      path when is_binary(path) and path != "" ->
        {:noreply, push_navigate(socket, to: path)}

      _ ->
        {:noreply, assign(socket, :editing_id, nil)}
    end
  end

  @impl true
  def handle_event("form_change", %{"operation" => params}, socket) do
    {:noreply, assign(socket, :form, Map.merge(socket.assigns.form, params))}
  end

  @impl true
  def handle_event("save_device", %{"operation" => params}, socket) do
    operation_id = String.trim(to_string(params["operation_id"] || ""))
    name = String.trim(to_string(params["name"] || operation_id))
    protocol = String.trim(to_string(params["protocol"] || "s7"))
    enabled = params["enabled"] in [true, "true", "on", "1"]
    min_interval_ms = trim(params["min_interval_ms"], "500")

    conn_config = extract_conn_config(protocol, params)

    attrs = %{
      operation_id: operation_id,
      name: name,
      protocol: protocol,
      enabled: enabled,
      min_interval_ms: min_interval_ms,
      conn_config: conn_config
    }

    res =
      case socket.assigns.editing_id do
        :new ->
          PlcDevices.create_device(attrs)

        id when is_integer(id) ->
          case PlcDevices.get_device(id) do
            nil -> {:error, :not_found}
            dev -> PlcDevices.update_device(dev, attrs)
          end

        _ ->
          PlcDevices.upsert_device(attrs)
      end

    case res do
      {:ok, device} ->
        Web.Plc.reload_device(device)
        devices = PlcDevices.list_devices()
        statuses = Map.put(socket.assigns.statuses, device.operation_id, Web.Plc.device_status(device.operation_id))

        case socket.assigns[:return_to] do
          path when is_binary(path) and path != "" ->
            {:noreply,
             socket
             |> put_flash(:info, "PLC 操作 [#{device.operation_id}] 已保存")
             |> push_navigate(to: path)}

          _ ->
            {:noreply,
             socket
             |> assign(:devices, devices)
             |> assign(:statuses, statuses)
             |> assign(:editing_id, nil)
             |> put_flash(:info, "PLC 操作 [#{device.operation_id}] 已保存")}
        end

      {:error, %Ecto.Changeset{} = cs} ->
        msg =
          cs
          |> Ecto.Changeset.traverse_errors(fn {m, _opts} -> m end)
          |> Enum.map_join("；", fn {k, vs} -> "#{k}: #{Enum.join(vs, ", ")}" end)

        {:noreply, put_flash(socket, :error, "保存失败: #{msg}")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "保存失败: #{inspect(reason)}")}
    end
  end

  @impl true
  def handle_event("toggle_device", %{"operation_id" => operation_id}, socket) do
    case PlcDevices.get_device_by_operation_id(operation_id) do
      nil ->
        {:noreply, socket}

      device ->
        new_enabled = !device.enabled

        case PlcDevices.toggle_enabled(operation_id, new_enabled) do
          {:ok, updated} ->
            if updated.enabled do
              Web.Plc.reload_device(updated)
            else
              Web.Plc.stop_device(updated.operation_id)
            end

            devices = PlcDevices.list_devices()
            statuses = Map.put(socket.assigns.statuses, updated.operation_id, Web.Plc.device_status(updated.operation_id))

            {:noreply,
             socket
             |> assign(:devices, devices)
             |> assign(:statuses, statuses)}

          {:error, _} ->
            {:noreply, put_flash(socket, :error, "切换状态失败")}
        end
    end
  end

  @impl true
  def handle_event("delete_device", %{"operation_id" => operation_id}, socket) do
    Web.Plc.stop_device(operation_id)
    PlcDevices.delete_device_by_operation_id(operation_id)
    devices = PlcDevices.list_devices()

    {:noreply,
     socket
     |> assign(:devices, devices)
     |> assign(:statuses, Map.delete(socket.assigns.statuses, operation_id))
     |> assign(:test_device, if(socket.assigns.test_device && socket.assigns.test_device.operation_id == operation_id, do: nil, else: socket.assigns.test_device))
     |> put_flash(:info, "已删除 PLC 操作 [#{operation_id}]")}
  end

  @impl true
  def handle_event("open_test_write", %{"operation_id" => operation_id}, socket) do
    case PlcDevices.get_device_by_operation_id(operation_id) do
      nil ->
        {:noreply, socket}

      device ->
        result = Web.Plc.test_write(device.operation_id, %{})

        socket =
          case result do
            :ok -> put_flash(socket, :info, "测试写入成功 (#{device.operation_id})")
            {:ok, _} -> put_flash(socket, :info, "测试写入成功 (#{device.operation_id})")
            {:error, reason} -> put_flash(socket, :error, "测试写入失败 (#{device.operation_id}): #{inspect(reason)}")
          end

        {:noreply, socket}
    end
  end

  @impl true
  def handle_event("close_test_write", _params, socket) do
    {:noreply, socket |> assign(:test_device, nil) |> assign(:test_result, nil)}
  end

  @impl true
  def handle_event("do_test_write", %{"test" => params}, socket) do
    case socket.assigns.test_device do
      nil ->
        {:noreply, socket}

      device ->
        result = Web.Plc.test_write(device.operation_id, params)

        test_result =
          case result do
            :ok -> {:ok, "写入成功 (#{device.operation_id})"}
            {:ok, _} -> {:ok, "写入成功 (#{device.operation_id})"}
            {:error, reason} -> {:error, "写入失败: #{inspect(reason)}"}
          end

        {:noreply,
         socket
         |> assign(:test_params, params)
         |> assign(:test_result, test_result)}
    end
  end

  @impl true
  def handle_event("toggle_lock", _params, socket) do
    new_locked = !socket.assigns.ui_locked
    Settings.set_ui_locked(new_locked)
    {:noreply, assign(socket, :ui_locked, new_locked)}
  end

  @impl true
  def handle_info({:plc_status, info}, socket) do
    statuses = Map.put(socket.assigns.statuses, info.operation_id, info)
    {:noreply, assign(socket, :statuses, statuses)}
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  defp default_form do
    %{
      "operation_id" => "op_1",
      "name" => "",
      "protocol" => "s7",
      "enabled" => true,
      "min_interval_ms" => "500",
      "ip" => "192.168.88.20",
      "port" => "502",
      "rack" => "0",
      "slot" => "1",
      "db_number" => "1",
      "start" => "0",
      "data_type" => "byte",
      "target_type" => "coil",
      "address" => "0",
      "tag_name" => "",
      "write_value" => "1",
      "serial_port" => "/dev/ttyUSB0",
      "baudrate" => "9600",
      "parity" => "none",
      "slave_id" => "1",
      "transport" => "udp",
      "route_path" => ""
    }
  end

  defp device_to_form(%PlcDevice{} = d) do
    cfg = PlcDevices.decode_conn_config(d)

    default_form()
    |> Map.merge(Map.new(cfg, fn {k, v} -> {to_string(k), to_string(v || "")} end))
    |> Map.put("operation_id", d.operation_id)
    |> Map.put("name", d.name)
    |> Map.put("protocol", d.protocol)
    |> Map.put("enabled", d.enabled)
    |> Map.put("min_interval_ms", to_string(d.min_interval_ms || 0))
  end

  defp extract_conn_config("s7", p) do
    %{
      "ip" => trim(p["ip"]),
      "rack" => trim(p["rack"], "0"),
      "slot" => trim(p["slot"], "1"),
      "db_number" => trim(p["db_number"], "1"),
      "start" => trim(p["start"], "0"),
      "data_type" => trim(p["data_type"], "byte"),
      "write_value" => trim(p["write_value"], "1")
    }
  end

  defp extract_conn_config("modbus_tcp", p) do
    %{
      "ip" => trim(p["ip"]),
      "port" => trim(p["port"], "502"),
      "slave_id" => trim(p["slave_id"], "1"),
      "target_type" => trim(p["target_type"], "coil"),
      "address" => trim(p["address"], "0"),
      "write_value" => trim(p["write_value"], "1")
    }
  end

  defp extract_conn_config("modbus_rtu", p) do
    %{
      "serial_port" => trim(p["serial_port"], "/dev/ttyUSB0"),
      "baudrate" => trim(p["baudrate"], "9600"),
      "parity" => trim(p["parity"], "none"),
      "slave_id" => trim(p["slave_id"], "1"),
      "target_type" => trim(p["target_type"], "coil"),
      "address" => trim(p["address"], "0"),
      "write_value" => trim(p["write_value"], "1")
    }
  end

  defp extract_conn_config("fins", p) do
    %{
      "ip" => trim(p["ip"]),
      "port" => trim(p["port"], "9600"),
      "transport" => trim(p["transport"], "udp"),
      "address" => trim(p["address"], "D0"),
      "data_type" => trim(p["data_type"], "word"),
      "write_value" => trim(p["write_value"], "1")
    }
  end

  defp extract_conn_config("ethernet_ip", p) do
    %{
      "ip" => trim(p["ip"]),
      "port" => trim(p["port"], "44818"),
      "route_path" => trim(p["route_path"]),
      "tag_name" => trim(p["tag_name"]),
      "data_type" => trim(p["data_type"], "dint"),
      "write_value" => trim(p["write_value"], "1")
    }
  end

  defp extract_conn_config(_, p), do: Map.drop(p, ["operation_id", "name", "protocol", "enabled"])

  defp default_test_params("s7"), do: %{"db_number" => "1", "start" => "0", "data_type" => "byte", "value" => "1"}
  defp default_test_params("modbus_tcp"), do: %{"slave_id" => "1", "target_type" => "coil", "address" => "0", "value" => "1"}
  defp default_test_params("modbus_rtu"), do: %{"slave_id" => "1", "target_type" => "coil", "address" => "0", "value" => "1"}
  defp default_test_params("fins"), do: %{"address" => "D0", "data_type" => "word", "value" => "1"}
  defp default_test_params("ethernet_ip"), do: %{"tag_name" => "Tag1", "data_type" => "dint", "value" => "1"}
  defp default_test_params(_), do: %{"address" => "0", "value" => "1"}

  defp trim(nil), do: ""
  defp trim(val), do: val |> to_string() |> String.trim()
  defp trim(nil, default), do: default
  defp trim("", default), do: default
  defp trim(val, _default), do: val |> to_string() |> String.trim()

  def protocol_label("s7"), do: "西门子 S7"
  def protocol_label("modbus_tcp"), do: "Modbus TCP"
  def protocol_label("modbus_rtu"), do: "Modbus RTU"
  def protocol_label("fins"), do: "欧姆龙 FINS"
  def protocol_label("ethernet_ip"), do: "EtherNet/IP"
  def protocol_label(other), do: other

  defp safe_return_to(path) when is_binary(path) do
    if String.starts_with?(path, "/") and not String.starts_with?(path, "//"), do: path, else: nil
  end

  defp safe_return_to(_), do: nil
end
