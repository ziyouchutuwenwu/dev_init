defmodule WebWeb.RulesLive do
  use WebWeb, :live_view

  alias Web.Orm.Entity.Rule
  alias Web.Orm.Query.PlcDevices
  alias Web.Orm.Query.Rules
  alias Web.Orm.Query.Settings
  alias Web.Orm.Query.Streams

  @impl true
  def mount(params, session, socket) do
    params = if is_map(params), do: params, else: %{}
    embedded? = session["embedded"] == true
    streams = Streams.list_streams()
    plc_devices = PlcDevices.list_devices()
    all_rules = Rules.list_rules()
    filter_stream_id = to_string(session["stream_id"] || "all")

    rules =
      if filter_stream_id == "all" or filter_stream_id == "" do
        all_rules
      else
        Rules.list_rules_by_stream(filter_stream_id)
      end

    {editing_id, editor} =
      case params["edit"] do
        id_str when is_binary(id_str) and id_str != "" ->
          case Rules.get_rule(id_str) do
            %Rule{} = r -> {r.id, rule_to_editor(r)}
            _ -> {nil, default_editor(streams)}
          end

        _ ->
          {nil, default_editor(streams)}
      end

    return_to = safe_return_to(params["return_to"])
    available_classes = classes_for_stream(streams, editor["stream_id"])
    collapsed_streams = MapSet.new()

    socket =
      socket
      |> assign(:embedded, embedded?)
      |> assign(:page_title, "规则")
      |> assign(:active_tab, :rules)
      |> assign(:ui_locked, Settings.ui_locked?())
      |> assign(:stream_list, streams)
      |> assign(:plc_devices, plc_devices)
      |> assign(:filter_stream_id, filter_stream_id)
      |> assign(:rules, rules)
      |> assign(:all_rules, all_rules)
      |> assign(:collapsed_streams, collapsed_streams)
      |> assign(:editing_id, editing_id)
      |> assign(:return_to, return_to)
      |> assign(:show_advanced, false)
      |> assign(:editor, editor)
      |> assign(:available_classes, available_classes)

    {:ok, socket}
  end

  @impl true
  def handle_event("filter_stream", %{"stream_id" => sid}, socket) do
    rules =
      if sid == "all" or sid == "" do
        Rules.list_rules()
      else
        Rules.list_rules_by_stream(sid)
      end

    {:noreply, socket |> assign(:filter_stream_id, sid) |> assign(:rules, rules)}
  end

  @impl true
  def handle_event("new_rule", _params, socket) do
    editor = default_editor(socket.assigns.stream_list)
    filter_sid = socket.assigns[:filter_stream_id]

    editor =
      if is_binary(filter_sid) and filter_sid not in ["", "all"] do
        Map.put(editor, "stream_id", filter_sid)
      else
        editor
      end

    available_classes = classes_for_stream(socket.assigns.stream_list, editor["stream_id"])

    {:noreply,
     socket
     |> assign(:plc_devices, PlcDevices.list_devices())
     |> assign(:editing_id, :new)
     |> assign(:show_advanced, false)
     |> assign(:editor, editor)
     |> assign(:available_classes, available_classes)}
  end

  @impl true
  def handle_event("toggle_advanced", _params, socket) do
    {:noreply, assign(socket, :show_advanced, !socket.assigns.show_advanced)}
  end

  @impl true
  def handle_event("edit_rule", %{"id" => id_str}, socket) do
    case Rules.get_rule(id_str) do
      nil ->
        {:noreply, put_flash(socket, :error, "规则不存在")}

      rule ->
        editor = rule_to_editor(rule)
        available_classes = classes_for_stream(socket.assigns.stream_list, editor["stream_id"])

        {:noreply,
         socket
         |> assign(:plc_devices, PlcDevices.list_devices())
         |> assign(:editing_id, rule.id)
         |> assign(:editor, editor)
         |> assign(:available_classes, available_classes)}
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
  def handle_event("toggle_rule", %{"id" => id_str}, socket) do
    case Rules.get_rule(id_str) do
      nil ->
        {:noreply, socket}

      rule ->
        Rules.toggle_enabled(rule.id, !rule.enabled)
        Web.Rules.Engine.reset_rule_state(rule.id)
        {:noreply, reload_rules(socket)}
    end
  end

  @impl true
  def handle_event("move_rule", %{"id" => id_str, "dir" => dir}, socket) when dir in ["up", "down"] do
    Rules.move_rule(id_str, dir)
    {:noreply, reload_rules(socket)}
  end

  @impl true
  def handle_event("move_child_rule", %{"parent-id" => parent_id, "idx" => idx_str, "dir" => dir}, socket)
      when dir in ["up", "down"] do
    with %Rule{} = parent <- Rules.get_rule(parent_id),
         {idx, ""} <- Integer.parse(to_string(idx_str)),
         cond_map when is_map(cond_map) <- Rules.decode_condition(parent),
         items when is_list(items) <- cond_map["items"] do
      new_items = swap_list_item(items, idx, dir)

      if new_items != items do
        new_cond = Map.put(cond_map, "items", new_items)

        case Rules.update_rule(parent, %{condition: new_cond}) do
          {:ok, updated} -> Web.Rules.Engine.reset_rule_state(updated.id)
          _ -> :ok
        end
      end

      {:noreply, reload_rules(socket)}
    else
      _ -> {:noreply, socket}
    end
  end

  @impl true
  def handle_event("toggle_stream_node", %{"stream-id" => sid}, socket) do
    collapsed = socket.assigns[:collapsed_streams] || MapSet.new()

    updated =
      if MapSet.member?(collapsed, sid) do
        MapSet.delete(collapsed, sid)
      else
        MapSet.put(collapsed, sid)
      end

    {:noreply, assign(socket, :collapsed_streams, updated)}
  end

  @impl true
  def handle_event("delete_rule", %{"id" => id_str}, socket) do
    case Rules.get_rule(id_str) do
      nil ->
        {:noreply, socket}

      rule ->
        Web.Rules.Engine.reset_rule_state(rule.id)
        cleanup_rule_plc(rule.id)
        Rules.delete_rule(rule)
        {:noreply, socket |> reload_rules() |> assign(:plc_devices, PlcDevices.list_devices()) |> put_flash(:info, "已删除联动规则 [#{rule.name}]")}
    end
  end

  @impl true
  def handle_event("update_meta", %{"rule" => params}, socket) do
    prev_stream_id = socket.assigns.editor["stream_id"]
    editor = socket.assigns.editor |> Map.merge(params)
    new_stream_id = editor["stream_id"]

    if new_stream_id != prev_stream_id do
      available_classes = classes_for_stream(socket.assigns.stream_list, new_stream_id)
      {:noreply, socket |> assign(:editor, editor) |> assign(:available_classes, available_classes)}
    else
      {:noreply, assign(socket, :editor, editor)}
    end
  end

  @impl true
  def handle_event("add_condition", _params, socket) do
    editor = socket.assigns.editor
    first_label = first_class_id(socket.assigns.available_classes)
    items = editor["cond_items"] ++ [default_condition_item(first_label)]
    {:noreply, assign(socket, :editor, Map.put(editor, "cond_items", items))}
  end

  @impl true
  def handle_event("add_condition_group", _params, socket) do
    editor = socket.assigns.editor
    first_label = first_class_id(socket.assigns.available_classes)
    group = %{"kind" => "group", "op" => "any", "items" => [default_condition_item(first_label)]}
    {:noreply, assign(socket, :editor, Map.put(editor, "cond_items", editor["cond_items"] ++ [group]))}
  end

  @impl true
  def handle_event("remove_condition", %{"idx" => idx_str}, socket) do
    idx = String.to_integer(idx_str)
    editor = socket.assigns.editor
    items = List.delete_at(editor["cond_items"], idx)
    {:noreply, assign(socket, :editor, Map.put(editor, "cond_items", items))}
  end

  @impl true
  def handle_event("move_condition", %{"idx" => idx_str, "dir" => dir}, socket) do
    idx = String.to_integer(idx_str)
    editor = socket.assigns.editor
    new_list = swap_list_item(editor["cond_items"] || [], idx, dir)
    {:noreply, assign(socket, :editor, Map.put(editor, "cond_items", new_list))}
  end

  @impl true
  def handle_event("update_condition", %{"idx" => idx_str} = params, socket) do
    idx = String.to_integer(idx_str)
    editor = socket.assigns.editor

    items =
      List.update_at(editor["cond_items"], idx, fn item ->
        Map.merge(item, Map.drop(params, ["idx", "_target"]))
      end)

    {:noreply, assign(socket, :editor, Map.put(editor, "cond_items", items))}
  end

  @impl true
  def handle_event("add_sub_condition", %{"idx" => idx_str}, socket) do
    idx = String.to_integer(idx_str)
    editor = socket.assigns.editor
    first_label = first_class_id(socket.assigns.available_classes)

    items =
      List.update_at(editor["cond_items"], idx, fn group ->
        Map.put(group, "items", (group["items"] || []) ++ [default_condition_item(first_label)])
      end)

    {:noreply, assign(socket, :editor, Map.put(editor, "cond_items", items))}
  end

  @impl true
  def handle_event("remove_sub_condition", %{"idx" => idx_str, "sub_idx" => sub_str}, socket) do
    idx = String.to_integer(idx_str)
    sub_idx = String.to_integer(sub_str)
    editor = socket.assigns.editor

    items =
      List.update_at(editor["cond_items"], idx, fn group ->
        Map.put(group, "items", List.delete_at(group["items"] || [], sub_idx))
      end)

    {:noreply, assign(socket, :editor, Map.put(editor, "cond_items", items))}
  end

  @impl true
  def handle_event("move_sub_condition", %{"idx" => idx_str, "sub_idx" => sub_str, "dir" => dir}, socket) do
    idx = String.to_integer(idx_str)
    sub_idx = String.to_integer(sub_str)
    editor = socket.assigns.editor

    items =
      List.update_at(editor["cond_items"], idx, fn group ->
        Map.put(group, "items", swap_list_item(group["items"] || [], sub_idx, dir))
      end)

    {:noreply, assign(socket, :editor, Map.put(editor, "cond_items", items))}
  end

  @impl true
  def handle_event("update_sub_condition", %{"idx" => idx_str, "sub_idx" => sub_str} = params, socket) do
    idx = String.to_integer(idx_str)
    sub_idx = String.to_integer(sub_str)
    editor = socket.assigns.editor

    items =
      List.update_at(editor["cond_items"], idx, fn group ->
        sub_items =
          List.update_at(group["items"] || [], sub_idx, fn sub ->
            Map.merge(sub, Map.drop(params, ["idx", "sub_idx", "_target"]))
          end)

        Map.put(group, "items", sub_items)
      end)

    {:noreply, assign(socket, :editor, Map.put(editor, "cond_items", items))}
  end

  @impl true
  def handle_event("add_action", %{"branch" => branch, "type" => type}, socket) do
    key = if branch == "else", do: "else_actions", else: "then_actions"
    editor = socket.assigns.editor
    new_action = default_action(type, socket.assigns.plc_devices)
    {:noreply, assign(socket, :editor, Map.put(editor, key, editor[key] ++ [new_action]))}
  end

  @impl true
  def handle_event("remove_action", %{"branch" => branch, "idx" => idx_str}, socket) do
    key = if branch == "else", do: "else_actions", else: "then_actions"
    idx = String.to_integer(idx_str)
    editor = socket.assigns.editor
    {:noreply, assign(socket, :editor, Map.put(editor, key, List.delete_at(editor[key], idx)))}
  end

  @impl true
  def handle_event("move_action", %{"branch" => branch, "idx" => idx_str, "dir" => dir}, socket) do
    key = if branch == "else", do: "else_actions", else: "then_actions"
    idx = String.to_integer(idx_str)
    editor = socket.assigns.editor
    list = editor[key]
    target = if dir == "up", do: idx - 1, else: idx + 1

    new_list =
      if target >= 0 and target < length(list) do
        a = Enum.at(list, idx)
        b = Enum.at(list, target)
        list |> List.replace_at(idx, b) |> List.replace_at(target, a)
      else
        list
      end

    {:noreply, assign(socket, :editor, Map.put(editor, key, new_list))}
  end

  @impl true
  def handle_event("update_action", %{"branch" => branch, "idx" => idx_str} = params, socket) do
    key = if branch == "else", do: "else_actions", else: "then_actions"
    idx = String.to_integer(idx_str)
    editor = socket.assigns.editor

    updated =
      List.update_at(editor[key], idx, fn act ->
        Map.merge(act, Map.drop(params, ["branch", "idx", "_target"]))
      end)

    {:noreply, assign(socket, :editor, Map.put(editor, key, updated))}
  end

  @impl true
  def handle_event("update_plc", %{"plc" => params}, socket) do
    editor = socket.assigns.editor
    old_plc = editor["plc"] || default_plc_form()
    new_proto = params["protocol"] || old_plc["protocol"]
    plc = Map.merge(old_plc, params)

    plc =
      if new_proto != old_plc["protocol"] do
        case new_proto do
          "s7" ->
            plc |> Map.put("data_type", "byte")

          "fins" ->
            plc |> Map.put("data_type", "word") |> Map.put("port", "9600")

          "ethernet_ip" ->
            plc |> Map.put("data_type", "dint") |> Map.put("port", "44818")

          "modbus_tcp" ->
            plc |> Map.put("port", "502")

          _ ->
            plc
        end
      else
        plc
      end

    plc = Map.put(plc, "enabled", true)
    {:noreply, assign(socket, :editor, Map.put(editor, "plc", plc)) |> assign(:save_error, nil)}
  end

  @impl true
  def handle_event("save_rule", _params, socket) do
    editor = socket.assigns.editor
    plc_form = editor["plc"] || default_plc_form()

    case validate_plc_form(plc_form) do
      {:error, msg} ->
        {:noreply, socket |> assign(:save_error, msg) |> put_flash(:error, msg)}

      :ok ->
        do_save_rule(assign(socket, :save_error, nil), editor, plc_form)
    end
  end

  defp do_save_rule(socket, editor, plc_form) do
    condition = %{
      "op" => editor["cond_op"] || "all",
      "items" => Enum.map(editor["cond_items"] || [], &encode_condition_item/1)
    }

    attrs = %{
      name: editor["name"],
      stream_id: editor["stream_id"],
      enabled: editor["enabled"] in [true, "true", "on", "1"],
      priority: editor["priority"],
      cooldown_sec: editor["cooldown_sec"],
      else_mode: editor["else_mode"],
      timeout_reset_sec: editor["timeout_reset_sec"],
      condition: condition
    }

    res =
      case socket.assigns.editing_id do
        :new ->
          Rules.create_rule(Map.merge(attrs, %{then_actions: [], else_actions: []}))

        id when is_integer(id) ->
          case Rules.get_rule(id) do
            nil -> {:error, :not_found}
            rule -> Rules.update_rule(rule, attrs)
          end

        _ ->
          Rules.create_rule(Map.merge(attrs, %{then_actions: [], else_actions: []}))
      end

    case res do
      {:ok, rule} ->
        then_actions = sync_rule_plc(rule, plc_form)
        {:ok, rule} = Rules.update_rule(rule, %{then_actions: then_actions})
        Web.Rules.Engine.reset_rule_state(rule.id)

        case socket.assigns[:return_to] do
          path when is_binary(path) and path != "" ->
            {:noreply,
             socket
             |> put_flash(:info, "联动规则 [#{rule.name}] 已保存")
             |> push_navigate(to: path)}

          _ ->
            {:noreply,
             socket
             |> reload_rules()
             |> assign(:plc_devices, PlcDevices.list_devices())
             |> assign(:editing_id, rule.id)
             |> assign(:editor, rule_to_editor(rule))
             |> assign(:last_saved_at, Calendar.strftime(DateTime.utc_now() |> DateTime.add(8 * 3600, :second), "%H:%M:%S"))
             |> put_flash(:info, "联动规则 [#{rule.name}] 已保存")}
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
  def handle_event("toggle_lock", _params, socket) do
    new_locked = !socket.assigns.ui_locked
    Settings.set_ui_locked(new_locked)
    {:noreply, assign(socket, :ui_locked, new_locked)}
  end

  defp reload_rules(socket) do
    sid = socket.assigns.filter_stream_id
    all_rules = Rules.list_rules()

    rules =
      if sid == "all" or sid == "" do
        all_rules
      else
        Enum.filter(all_rules, &(&1.stream_id == sid))
      end

    socket |> assign(:rules, rules) |> assign(:all_rules, all_rules)
  end

  defp default_editor(streams) do
    first_stream = case streams do [s | _] -> s.stream_id; _ -> "" end
    first_label = streams |> classes_for_stream(first_stream) |> first_class_id()

    %{
      "name" => "",
      "stream_id" => first_stream,
      "enabled" => true,
      "priority" => "100",
      "cooldown_sec" => "0",
      "else_mode" => "on_event",
      "timeout_reset_sec" => "0",
      "cond_op" => "all",
      "cond_items" => [default_condition_item(first_label)],
      "then_actions" => [],
      "else_actions" => [],
      "plc" => default_plc_form()
    }
  end

  defp default_plc_form do
    %{
      "enabled" => true,
      "protocol" => "modbus_tcp",
      "ip" => "192.168.88.20",
      "port" => "502",
      "slave_id" => "1",
      "target_type" => "coil",
      "address" => "0",
      "write_value" => "1",
      "rack" => "0",
      "slot" => "1",
      "db_number" => "1",
      "start" => "0",
      "data_type" => "byte",
      "tag_name" => "",
      "serial_port" => "/dev/ttyUSB0",
      "baudrate" => "9600",
      "parity" => "none",
      "transport" => "udp",
      "route_path" => "",
      "min_interval_ms" => "500"
    }
  end

  defp load_rule_plc_form(%Rule{} = rule) do
    op_id =
      rule
      |> Rules.decode_then_actions()
      |> Enum.find(&(&1["type"] == "plc_write"))
      |> case do
        %{"operation_id" => id} when is_binary(id) and id != "" -> id
        %{"plc_id" => id} when is_binary(id) and id != "" -> id
        _ -> "rule_#{rule.id}"
      end

    case PlcDevices.get_device_by_operation_id(op_id) do
      %Web.Orm.Entity.PlcDevice{} = d ->
        cfg = PlcDevices.decode_conn_config(d)

        default_plc_form()
        |> Map.merge(Map.new(cfg, fn {k, v} -> {to_string(k), to_string(v || "")} end))
        |> Map.put("protocol", d.protocol)
        |> Map.put("enabled", d.enabled)
        |> Map.put("min_interval_ms", to_string(d.min_interval_ms || 0))

      nil ->
        Map.put(default_plc_form(), "enabled", false)
    end
  end

  defp validate_plc_form(plc) when is_map(plc) do
    proto = to_string(plc["protocol"] || "modbus_tcp") |> String.trim()
    val = plc["write_value"]

    with :ok <- check_int_range(plc["min_interval_ms"], 0, 86_400_000, "最小间隔(ms)") do
      case proto do
        "s7" ->
          with :ok <- check_ipv4(plc["ip"]),
               :ok <- check_int_range(plc["rack"], 0, 15, "机架 (Rack)"),
               :ok <- check_int_range(plc["slot"], 0, 31, "槽号 (Slot)"),
               :ok <- check_int_range(plc["db_number"], 1, 65_535, "DB 块"),
               :ok <- check_int_range(plc["start"], 0, 65_535, "偏移量") do
            case to_string(plc["data_type"] || "byte") do
              "byte" -> check_int_range(val, 0, 255, "S7 Byte 写入值")
              "word" -> check_int_range(val, 0, 65_535, "S7 Word 写入值")
              "dword" -> check_int_range(val, 0, 4_294_967_295, "S7 DWord 写入值")
              "real" -> check_number(val, "S7 Real 写入值")
              other -> {:error, "不支持的 S7 数据类型: #{other}"}
            end
          end

        "modbus_tcp" ->
          with :ok <- check_ipv4(plc["ip"]),
               :ok <- check_int_range(plc["port"], 1, 65_535, "端口"),
               :ok <- check_int_range(plc["slave_id"], 1, 247, "从站 ID"),
               :ok <- check_int_range(plc["address"], 0, 65_535, "地址") do
            check_modbus_value(plc["target_type"] || "coil", val)
          end

        "modbus_rtu" ->
          with :ok <- check_non_empty(plc["serial_port"], "串口"),
               :ok <- check_int_range(plc["baudrate"], 300, 921_600, "波特率"),
               :ok <- check_enum(plc["parity"] || "none", ~w(none even odd), "校验位"),
               :ok <- check_int_range(plc["slave_id"], 1, 247, "从站 ID"),
               :ok <- check_int_range(plc["address"], 0, 65_535, "地址") do
            check_modbus_value(plc["target_type"] || "coil", val)
          end

        "fins" ->
          with :ok <- check_ipv4(plc["ip"]),
               :ok <- check_int_range(plc["port"], 1, 65_535, "端口"),
               :ok <- check_enum(plc["transport"] || "udp", ~w(udp tcp), "传输协议"),
               :ok <- check_non_empty(plc["address"], "FINS 地址") do
            case to_string(plc["data_type"] || "word") do
              "bool" -> check_bool_or_bit(val, "FINS Bool 写入值")
              "word" -> check_int_list_range(val, 0, 65_535, "FINS Word 写入值")
              other -> {:error, "不支持的 FINS 数据类型: #{other}"}
            end
          end

        "ethernet_ip" ->
          with :ok <- check_ipv4(plc["ip"]),
               :ok <- check_int_range(plc["port"], 1, 65_535, "端口"),
               :ok <- check_non_empty(plc["tag_name"], "Tag 名称") do
            case to_string(plc["data_type"] || "dint") do
              "bool" -> check_bool_or_bit(val, "EtherNet/IP Bool 写入值")
              "sint" -> check_int_range(val, -128, 127, "EtherNet/IP SINT 写入值")
              "int" -> check_int_range(val, -32_768, 32_767, "EtherNet/IP INT 写入值")
              "dint" -> check_int_range(val, -2_147_483_648, 2_147_483_647, "EtherNet/IP DINT 写入值")
              "real" -> check_number(val, "EtherNet/IP Real 写入值")
              other -> {:error, "不支持的 EtherNet/IP 数据类型: #{other}"}
            end
          end

        other ->
          {:error, "不支持的 PLC 协议: #{other}"}
      end
    end
  end

  defp check_modbus_value("coil", val), do: check_bool_or_bit(val, "Modbus 线圈写入值")
  defp check_modbus_value("holding_register", val), do: check_int_list_range(val, 0, 65_535, "Modbus 保持寄存器写入值")
  defp check_modbus_value(other, _val), do: {:error, "不支持的 Modbus 目标类型: #{other}"}

  defp check_ipv4(ip) do
    case Web.Plc.parse_ipv4(ip) do
      {:ok, _} -> :ok
      {:error, _} -> {:error, "PLC IP 格式不正确: #{inspect(ip)}"}
    end
  end

  defp check_non_empty(val, label) do
    if is_binary(val) and String.trim(val) != "", do: :ok, else: {:error, "#{label}不能为空"}
  end

  defp check_enum(val, allowed, label) do
    if to_string(val) in allowed, do: :ok, else: {:error, "#{label}无效: #{val}"}
  end

  defp check_bool_or_bit(val, label) do
    s = to_string(val || "") |> String.trim() |> String.downcase()
    if s in ["0", "1", "true", "false"], do: :ok, else: {:error, "#{label}仅允许 0 或 1"}
  end

  defp check_number(val, label) do
    case Web.Plc.parse_number(val) do
      {:ok, _} -> :ok
      {:error, _} -> {:error, "#{label}必须是合法数字"}
    end
  end

  defp check_int_range(val, min_v, max_v, label) do
    case Web.Plc.parse_int(val) do
      {:ok, n} when n >= min_v and n <= max_v ->
        :ok

      {:ok, n} ->
        {:error, "#{label}超出范围：#{n}（允许 #{min_v} ~ #{max_v}）"}

      {:error, _} ->
        {:error, "#{label}必须是整数（允许 #{min_v} ~ #{max_v}）"}
    end
  end

  defp check_int_list_range(val, min_v, max_v, label) do
    case Web.Plc.parse_int_list(val) do
      {:ok, n} when is_integer(n) ->
        if n >= min_v and n <= max_v,
          do: :ok,
          else: {:error, "#{label}超出范围：#{n}（允许 #{min_v} ~ #{max_v}）"}

      {:ok, list} when is_list(list) ->
        case Enum.find(list, fn n -> n < min_v or n > max_v end) do
          nil -> :ok
          bad -> {:error, "#{label}超出范围：#{bad}（允许 #{min_v} ~ #{max_v}）"}
        end

      {:error, _} ->
        {:error, "#{label}必须是整数（允许 #{min_v} ~ #{max_v}）"}
    end
  end

  defp sync_rule_plc(%Rule{} = rule, plc_form) do
    op_id = "rule_#{rule.id}"

    conn_config =
      plc_form
      |> Map.drop(["enabled", "protocol", "min_interval_ms"])
      |> Enum.reject(fn {k, _v} -> String.starts_with?(to_string(k), "_unused_") end)
      |> Map.new()

    attrs = %{
      operation_id: op_id,
      name: if(String.trim(to_string(rule.name || "")) != "", do: rule.name, else: op_id),
      protocol: to_string(plc_form["protocol"] || "modbus_tcp"),
      enabled: true,
      min_interval_ms: parse_int(plc_form["min_interval_ms"], 500),
      conn_config: conn_config
    }

    res =
      case PlcDevices.get_device_by_operation_id(op_id) do
        nil -> PlcDevices.create_device(attrs)
        existing -> PlcDevices.update_device(existing, attrs)
      end

    case res do
      {:ok, dev} -> Web.Plc.reload_device(dev)
      _ -> :ok
    end

    [%{"type" => "plc_write", "operation_id" => op_id}]
  end

  defp cleanup_rule_plc(rule_id) do
    op_id = "rule_#{rule_id}"
    Web.Plc.stop_device(op_id)

    case PlcDevices.get_device_by_operation_id(op_id) do
      nil -> :ok
      dev -> PlcDevices.delete_device(dev)
    end
  end

  defp default_condition_item(default_label \\ "") do
    %{
      "kind" => "atom",
      "type" => "class_present",
      "label" => default_label,
      "count_op" => "gte",
      "min_count" => "1",
      "max_count" => "",
      "min_conf" => "0.0",
      "operator" => "contains",
      "value" => "",
      "rule_id" => ""
    }
  end

  defp first_class_id([%{id: id} | _]), do: to_string(id)
  defp first_class_id(_), do: ""

  defp classes_for_stream(streams, stream_id) when is_list(streams) and is_binary(stream_id) do
    case Enum.find(streams, &(&1.stream_id == stream_id)) do
      nil ->
        []

      stream ->
        label_map = Web.ModelLoader.label_display_map()

        selected_ids =
          case Jason.decode(stream.zone_config || "{}") do
            {:ok, %{"target_classes" => tc}} when is_list(tc) and tc != [] -> tc
            _ -> []
          end

        raw_ids =
          if selected_ids != [] do
            selected_ids
          else
            stream.model
            |> to_string()
            |> String.split(",", trim: true)
            |> Enum.flat_map(fn mid ->
              Web.ModelLoader.classes_for_model(String.trim(mid)) |> Enum.map(& &1.id)
            end)
            |> Enum.uniq()
          end

        Enum.map(raw_ids, fn cid ->
          id = to_string(cid)
          lower = String.downcase(id)
          cn = label_map[id] || label_map[lower] || label_map[String.replace(lower, "_", "-")] || id
          %{id: id, name: cn}
        end)
    end
  end

  defp classes_for_stream(_, _), do: []

  defp default_action("plc_write", devices) do
    first_op = case devices do [d | _] -> d.operation_id; _ -> "" end

    %{
      "type" => "plc_write",
      "operation_id" => first_op
    }
  end

  defp default_action("delay", _devices), do: %{"type" => "delay", "ms" => "500"}
  defp default_action("alert", _devices), do: %{"type" => "alert", "level" => "warning", "message" => ""}
  defp default_action("webhook", _devices), do: %{"type" => "webhook", "url" => ""}
  defp default_action(_, _devices), do: %{"type" => "alert", "level" => "info", "message" => ""}

  defp rule_to_editor(%Rule{} = rule) do
    cond_map = Rules.decode_condition(rule)
    raw_items = if is_list(cond_map["items"]), do: cond_map["items"], else: []

    %{
      "name" => rule.name,
      "stream_id" => rule.stream_id,
      "enabled" => rule.enabled,
      "priority" => to_string(rule.priority),
      "cooldown_sec" => to_string(rule.cooldown_sec),
      "else_mode" => rule.else_mode,
      "timeout_reset_sec" => to_string(rule.timeout_reset_sec),
      "cond_op" => cond_map["op"] || "all",
      "cond_items" => Enum.map(raw_items, &decode_condition_item/1),
      "then_actions" => Rules.decode_then_actions(rule) |> Enum.map(&stringify_map/1),
      "else_actions" => Rules.decode_else_actions(rule) |> Enum.map(&stringify_map/1),
      "plc" => load_rule_plc_form(rule)
    }
  end

  defp decode_condition_item(%{"op" => op, "items" => items}) when is_list(items) do
    %{"kind" => "group", "op" => op, "items" => Enum.map(items, &decode_condition_item/1)}
  end

  defp decode_condition_item(map) when is_map(map) do
    base =
      default_condition_item()
      |> Map.merge(stringify_map(map))
      |> Map.put("kind", "atom")

    if base["type"] == "class_present" do
      min_c = parse_int(base["min_count"], 1)
      max_c = parse_optional_int(base["max_count"])

      count_op =
        cond do
          is_nil(max_c) -> "gte"
          min_c == 0 -> "lte"
          min_c == max_c -> "eq"
          true -> "between"
        end

      count_val =
        case count_op do
          "lte" -> to_string(max_c)
          _ -> to_string(min_c)
        end

      base
      |> Map.put("count_op", count_op)
      |> Map.put("min_count", count_val)
      |> Map.put("max_count", if(is_nil(max_c), do: "", else: to_string(max_c)))
    else
      base
    end
  end

  defp encode_condition_item(%{"kind" => "group", "op" => op, "items" => items}) do
    %{"op" => op || "any", "items" => Enum.map(items || [], &encode_condition_item/1)}
  end

  defp encode_condition_item(%{"type" => "class_present"} = item) do
    count_op = item["count_op"] || "gte"
    val = max(0, parse_int(item["min_count"], 1))
    max_val = max(val, parse_int(item["max_count"], val))

    {min_count, max_count} =
      case count_op do
        "eq" -> {val, val}
        "lte" -> {0, val}
        "between" -> {val, max_val}
        _ -> {max(1, val), nil}
      end

    base = %{
      "type" => "class_present",
      "label" => item["label"] || "",
      "min_count" => min_count,
      "min_conf" => parse_float(item["min_conf"], 0.0)
    }

    if is_nil(max_count), do: base, else: Map.put(base, "max_count", max_count)
  end

  defp encode_condition_item(%{"type" => "class_absent"} = item) do
    %{
      "type" => "class_absent",
      "label" => item["label"] || "",
      "min_conf" => parse_float(item["min_conf"], 0.0)
    }
  end

  defp encode_condition_item(%{"type" => "text_match"} = item) do
    %{
      "type" => "text_match",
      "label" => item["label"] || "",
      "operator" => item["operator"] || "contains",
      "value" => item["value"] || "",
      "min_conf" => parse_float(item["min_conf"], 0.0)
    }
  end

  defp encode_condition_item(item), do: Map.delete(item, "kind")

  defp stringify_map(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {to_string(k), if(is_binary(v) or is_number(v) or is_boolean(v), do: to_string(v), else: v)} end)
  end

  defp parse_int(v, _d) when is_integer(v), do: v

  defp parse_int(v, d) when is_binary(v) do
    case Integer.parse(String.trim(v)) do
      {n, _} -> n
      _ -> d
    end
  end

  defp parse_int(_, d), do: d

  defp parse_optional_int(nil), do: nil
  defp parse_optional_int(""), do: nil
  defp parse_optional_int(v) when is_integer(v), do: v

  defp parse_optional_int(v) when is_binary(v) do
    case Integer.parse(String.trim(v)) do
      {n, _} -> n
      _ -> nil
    end
  end

  defp parse_optional_int(_), do: nil

  defp parse_float(v, _d) when is_float(v), do: v
  defp parse_float(v, _d) when is_integer(v), do: v * 1.0

  defp parse_float(v, d) when is_binary(v) do
    case Float.parse(String.trim(v)) do
      {f, _} -> f
      _ -> d
    end
  end

  defp parse_float(_, d), do: d

  def selectable_rules(all_rules, editing_id) when is_list(all_rules) do
    Enum.reject(all_rules, fn r -> r.id == editing_id end)
  end

  def selectable_rules(_, _), do: []

  def action_type_label("plc_write"), do: "执行"
  def action_type_label("delay"), do: "间隔延时"
  def action_type_label("alert"), do: "推送告警"
  def action_type_label("webhook"), do: "Webhook"
  def action_type_label(other), do: other

  def build_rule_tree(rules, _all_rules) when is_list(rules) do
    rules
    |> Enum.group_by(& &1.stream_id)
    |> Enum.sort_by(fn {sid, _} -> sid end)
    |> Enum.map(fn {stream_id, stream_rules} ->
      total_top = length(stream_rules)

      nodes =
        stream_rules
        |> Enum.with_index()
        |> Enum.map(fn {rule, idx} ->
          %{
            rule: rule,
            idx: idx,
            total: total_top,
            is_first: idx == 0,
            is_last: idx == total_top - 1,
            children: []
          }
        end)

      %{
        stream_id: stream_id,
        count: length(stream_rules),
        nodes: nodes
      }
    end)
  end

  def bound_plc_labels(%Rule{} = rule, plc_devices) do
    dev_map = Map.new(plc_devices, &{&1.operation_id, &1})

    rule
    |> Rules.decode_then_actions()
    |> Enum.filter(&(&1["type"] == "plc_write"))
    |> Enum.map(&to_string(&1["operation_id"] || &1["plc_id"] || ""))
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.map(fn op_id ->
      case Map.get(dev_map, op_id) do
        %Web.Orm.Entity.PlcDevice{} = d ->
          cfg = PlcDevices.decode_conn_config(d)
          ip = cfg["ip"] || cfg["serial_port"] || ""
          port = if cfg["port"] not in [nil, ""], do: ":#{cfg["port"]}", else: ""
          val = cfg["write_value"] || ""

          target =
            case d.protocol do
              "s7" -> "DB#{cfg["db_number"]}.#{cfg["start"]}"
              "ethernet_ip" -> cfg["tag_name"] || ""
              "fins" -> cfg["address"] || ""
              _ -> "#{cfg["target_type"] || "coil"}##{cfg["address"] || "0"}"
            end

          "#{d.protocol} #{ip}#{port} #{target}=#{val}"

        _ ->
          op_id
      end
    end)
  end

  def condition_summary(%Rule{} = rule) do
    cond_map = Rules.decode_condition(rule)
    sep = if cond_map["op"] == "any", do: " 或 ", else: " 且 "
    items = cond_map["items"] || []
    label_map = Web.ModelLoader.label_display_map()

    parts =
      items
      |> Enum.map(&format_cond_atom(&1, label_map))
      |> Enum.reject(&(&1 == ""))

    case parts do
      [] -> "未配置条件"
      list -> Enum.join(list, sep)
    end
  end

  defp display_label(raw, label_map) do
    id = to_string(raw || "")
    lower = String.downcase(id)

    label_map[id] ||
      label_map[lower] ||
      label_map[String.replace(lower, "_", "-")] ||
      label_map[String.replace(lower, "-", "_")] ||
      id
  end

  defp format_cond_atom(%{"type" => "class_present"} = item, label_map) do
    label = display_label(item["label"], label_map)
    min_c = parse_int(item["min_count"], 1)
    max_c = parse_optional_int(item["max_count"])

    count_str =
      cond do
        is_nil(max_c) and min_c > 1 -> " ≥#{min_c}"
        min_c == 0 and not is_nil(max_c) -> " ≤#{max_c}"
        min_c == max_c and min_c > 1 -> " =#{min_c}"
        not is_nil(max_c) and min_c != max_c -> " #{min_c}~#{max_c}"
        true -> ""
      end

    "检测到 #{label}#{count_str}"
  end

  defp format_cond_atom(%{"type" => "class_absent"} = item, label_map) do
    "未检测到 #{display_label(item["label"], label_map)}"
  end

  defp format_cond_atom(%{"type" => "text_match"} = item, _label_map) do
    op =
      case item["operator"] do
        "equals" -> "等于"
        "regex" -> "正则"
        _ -> "包含"
      end

    "文字#{op}「#{item["value"] || ""}」"
  end

  defp format_cond_atom(_, _label_map), do: ""

  defp swap_list_item(list, idx, dir) when is_list(list) do
    target = if dir == "up", do: idx - 1, else: idx + 1

    if idx >= 0 and target >= 0 and idx < length(list) and target < length(list) do
      a = Enum.at(list, idx)
      b = Enum.at(list, target)
      list |> List.replace_at(idx, b) |> List.replace_at(target, a)
    else
      list
    end
  end

  defp safe_return_to(path) when is_binary(path) do
    if String.starts_with?(path, "/") and not String.starts_with?(path, "//"), do: path, else: nil
  end

  defp safe_return_to(_), do: nil
end
