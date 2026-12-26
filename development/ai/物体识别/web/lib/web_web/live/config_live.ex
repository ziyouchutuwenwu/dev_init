defmodule WebWeb.ConfigLive do
  use WebWeb, :live_view
  require Logger

  alias Web.Orm.Query.Settings
  alias Web.Orm.Query.Streams
  alias Web.DataSync

  @impl true
  def mount(_params, _session, socket) do
    gateway_url = Settings.get_gateway_url() || ""
    all_models = Web.ModelLoader.load_model_label_info()

    if connected?(socket) and is_binary(gateway_url) and String.trim(gateway_url) != "" do
      send(self(), :async_load_remote_models)
    end

    streams =
      case Streams.list_streams() do
        [] ->
          first_id = case all_models do [first | _] -> first.id; _ -> "anfang" end
          [
            %{
              stream_id: "aaa",
              rtsp_url: "rtsp://192.168.88.20:8554/file_01",
              title: "aaa",
              enabled: false,
              position: 1,
              model: first_id,
              selected_classes: Web.ModelLoader.default_classes_for_model(first_id),
              zone_config: nil,
              plc: %{},
              plc_config: nil
            }
          ]

        list ->
          Enum.map(list, &normalize_stream/1)
      end

    current_idx = nil
    active_model = ""
    all_classes = []
    selected_classes = []

    socket =
      socket
      |> assign(:page_title, "系统配置")
      |> assign(:active_tab, :config)
      |> assign(:gateway_url, gateway_url)
      |> assign(
        :gateway_status,
        if(String.trim(gateway_url) == "", do: :unconfigured, else: :checking)
      )
      |> assign(:alert_callback_url, Application.fetch_env!(:web, :alert_callback_url))
      |> assign(:alert_cooldown_sec, Settings.get_alert_cooldown_sec() || "1")
      |> assign(:alert_timeout_sec, Settings.get_alert_timeout_sec() || "3")
      |> assign(:config_streams, streams)
      |> assign(:current_stream_idx, current_idx)
      |> assign(:active_panel, :classes)
      |> assign(:all_models, all_models)
      |> assign(:active_model, active_model)
      |> assign(:all_classes, all_classes)
      |> assign(:selected_classes, selected_classes)
      |> assign(:class_search, "")
      |> assign(:matched_class_ids, MapSet.new())
      |> assign(:flash_timer, nil)

    {:ok, socket}
  end

  @impl true
  def handle_event("select_stream_to_config", %{"index" => idx_str} = params, socket) do
    idx =
      case Integer.parse(idx_str) do
        {n, _} -> max(0, min(n, length(socket.assigns.config_streams) - 1))
        _ -> 0
      end

    active_panel = if(params["panel"] == "plc", do: :plc, else: :classes)
    stream = Enum.at(socket.assigns.config_streams, idx)
    model = (stream && stream.model) || ""
    classes = Web.ModelLoader.classes_for_model(model)
    selected = (stream && stream.selected_classes) || Web.ModelLoader.default_classes_for_model(model)
    matched = compute_matched_ids(classes, socket.assigns.class_search)

    {:noreply,
     socket
     |> assign(:current_stream_idx, idx)
     |> assign(:active_panel, active_panel)
     |> assign(:active_model, model)
     |> assign(:all_classes, classes)
     |> assign(:selected_classes, selected)
     |> assign(:matched_class_ids, matched)}
  end

  @impl true
  def handle_event("toggle_stream_enabled", %{"index" => idx_str, "enabled" => enabled_str}, socket) do
    new_enabled = enabled_str in [true, "true"]

    case Integer.parse(to_string(idx_str)) do
      {idx, _} when idx >= 0 and idx < length(socket.assigns.config_streams) ->
        updated_streams =
          List.update_at(socket.assigns.config_streams, idx, fn s ->
            stream_id = s[:stream_id] || s["stream_id"]

            if is_binary(stream_id) and stream_id != "" do
              case Streams.update_stream_enabled(stream_id, new_enabled) do
                {:ok, _} -> :ok
                {:error, :not_found} -> :ok
                {:error, reason} -> Logger.warning("[config] 更新通道 [#{stream_id}] enabled 失败: #{inspect(reason)}")
              end
            end

            Map.put(s, :enabled, new_enabled)
          end)

        {:noreply, assign(socket, :config_streams, updated_streams)}

      _ ->
        {:noreply, socket}
    end
  end

  @impl true
  def handle_event("validate", params, socket) do
    streams =
      parse_streams(
        params["streams"] || get_in(params, ["config", "streams"]),
        socket.assigns.config_streams
      )

    changed_model_idx =
      Enum.find_index(Enum.with_index(streams), fn {s, i} ->
        old_s = Enum.at(socket.assigns.config_streams, i)
        old_s && to_string(s.model) != to_string(old_s.model)
      end)

    current_idx =
      case changed_model_idx do
        nil ->
          if is_integer(socket.assigns.current_stream_idx) do
            max(0, min(socket.assigns.current_stream_idx, max(0, length(streams) - 1)))
          else
            nil
          end

        idx ->
          idx
      end

    current_stream = if is_integer(current_idx), do: Enum.at(streams, current_idx), else: nil
    active_model = (current_stream && (current_stream[:model] || current_stream["model"])) || (if is_nil(current_idx), do: "", else: socket.assigns.active_model)
    classes = if active_model != "", do: Web.ModelLoader.classes_for_model(active_model), else: []
    selected = (current_stream && (current_stream[:selected_classes] || current_stream["selected_classes"])) || []

    class_search =
      case params["class_search"] do
        nil -> socket.assigns.class_search
        val -> String.trim(val)
      end

    matched_ids = compute_matched_ids(classes, class_search)

    {:noreply,
     socket
     |> assign(:gateway_url, params["gateway_url"] || get_in(params, ["config", "gateway_url"]) || socket.assigns.gateway_url)
     |> assign(
       :alert_cooldown_sec,
       params["alert_cooldown_sec"] || get_in(params, ["config", "alert_cooldown_sec"]) || socket.assigns.alert_cooldown_sec
     )
     |> assign(
       :alert_timeout_sec,
       params["alert_timeout_sec"] || get_in(params, ["config", "alert_timeout_sec"]) || socket.assigns.alert_timeout_sec
     )
     |> assign(:config_streams, streams)
     |> assign(:current_stream_idx, current_idx)
     |> assign(:active_model, active_model)
     |> assign(:all_classes, classes)
     |> assign(:selected_classes, selected)
     |> assign(:class_search, class_search)
     |> assign(:matched_class_ids, matched_ids)}
  end

  @impl true
  def handle_event("search_classes", params, socket) do
    query =
      case params do
        %{"value" => v} -> v
        %{"class_search" => v} -> v
        %{"query" => v} -> v
        _ -> ""
      end
      |> String.trim()

    matched = compute_matched_ids(socket.assigns.all_classes, query)

    {:noreply,
     socket
     |> assign(:class_search, query)
     |> assign(:matched_class_ids, matched)}
  end

  @impl true
  def handle_event("clear_search", _params, socket) do
    {:noreply,
     socket
     |> assign(:class_search, "")
     |> assign(:matched_class_ids, MapSet.new())}
  end

  @impl true
  def handle_event("toggle_class", %{"id" => class_id}, socket) do
    idx = socket.assigns.current_stream_idx
    streams = socket.assigns.config_streams

    if is_nil(idx) do
      {:noreply, socket}
    else
      case Enum.at(streams, idx) do
        nil ->
          {:noreply, socket}

        stream ->
          current = stream.selected_classes || []

          updated_classes =
            if class_id in current do
              List.delete(current, class_id)
            else
              current ++ [class_id]
            end

          updated_stream = Map.put(stream, :selected_classes, updated_classes)
          updated_streams = List.replace_at(streams, idx, updated_stream)

          {:noreply,
           socket
           |> assign(:config_streams, updated_streams)
           |> assign(:selected_classes, updated_classes)}
      end
    end
  end

  @impl true
  def handle_event("select_all_classes", _params, socket) do
    idx = socket.assigns.current_stream_idx
    streams = socket.assigns.config_streams

    if is_nil(idx) do
      {:noreply, socket}
    else
      case Enum.at(streams, idx) do
        nil ->
          {:noreply, socket}

        stream ->
          all = Enum.map(socket.assigns.all_classes, & &1.id)
          updated_stream = Map.put(stream, :selected_classes, all)
          updated_streams = List.replace_at(streams, idx, updated_stream)

          {:noreply,
           socket
           |> assign(:config_streams, updated_streams)
           |> assign(:selected_classes, all)}
      end
    end
  end

  @impl true
  def handle_event("clear_all_classes", _params, socket) do
    idx = socket.assigns.current_stream_idx
    streams = socket.assigns.config_streams

    if is_nil(idx) do
      {:noreply, socket}
    else
      case Enum.at(streams, idx) do
        nil ->
          {:noreply, socket}

        stream ->
          updated_stream = Map.put(stream, :selected_classes, [])
          updated_streams = List.replace_at(streams, idx, updated_stream)

          {:noreply,
           socket
           |> assign(:config_streams, updated_streams)
           |> assign(:selected_classes, [])}
      end
    end
  end

  @impl true
  def handle_event("add_stream", params, socket) do
    current_streams =
      parse_streams(
        params["streams"] || get_in(params, ["config", "streams"]),
        socket.assigns.config_streams
      )

    existing_ids =
      current_streams
      |> Enum.map(&to_string(&1[:stream_id] || &1["stream_id"] || ""))
      |> MapSet.new()

    next_idx =
      Stream.iterate(1, &(&1 + 1))
      |> Enum.find(fn i -> !MapSet.member?(existing_ids, "stream_#{i}") end)

    new_id = "stream_#{next_idx}"

    new_stream = %{
      stream_id: new_id,
      rtsp_url: "rtsp://192.168.88.20:8554/live",
      title: "通道 #{next_idx}: #{new_id}",
      enabled: false,
      position: next_idx,
      model: Web.ModelLoader.first_model_id(),
      selected_classes: Web.ModelLoader.default_classes_for_model(Web.ModelLoader.first_model_id()),
      target_cooldowns: %{},
      zone_config: nil,
      plc: %{},
      plc_config: nil
    }

    updated_streams = current_streams ++ [new_stream]
    new_idx = length(updated_streams) - 1

    classes = Web.ModelLoader.classes_for_model(Web.ModelLoader.first_model_id())
    matched = compute_matched_ids(classes, socket.assigns.class_search)

    {:noreply,
     socket
     |> assign(:config_streams, updated_streams)
     |> assign(:current_stream_idx, new_idx)
     |> assign(:active_model, Web.ModelLoader.first_model_id())
     |> assign(:all_classes, classes)
     |> assign(:selected_classes, new_stream.selected_classes)
     |> assign(:matched_class_ids, matched)}
  end

  @impl true
  def handle_event("remove_stream", %{"index" => idx_str} = params, socket) do
    idx = String.to_integer(idx_str)
    streams =
      parse_streams(
        params["streams"] || get_in(params, ["config", "streams"]),
        socket.assigns.config_streams
      )

    if length(streams) <= 1 do
      {:noreply, put_flash(socket, :error, "请至少保留一路摄像头通道")}
    else
      updated = List.delete_at(streams, idx)
      new_idx =
        cond do
          is_nil(socket.assigns.current_stream_idx) ->
            nil

          socket.assigns.current_stream_idx == idx ->
            nil

          socket.assigns.current_stream_idx > idx ->
            socket.assigns.current_stream_idx - 1

          true ->
            socket.assigns.current_stream_idx
        end

      current_stream = if is_integer(new_idx), do: Enum.at(updated, new_idx), else: nil
      model = (current_stream && (current_stream[:model] || current_stream["model"])) || ""
      classes = if model != "", do: Web.ModelLoader.classes_for_model(model), else: []
      selected =
        (current_stream && (current_stream[:selected_classes] || current_stream["selected_classes"])) || []
      matched = compute_matched_ids(classes, socket.assigns.class_search)

      {:noreply,
       socket
       |> assign(:config_streams, updated)
       |> assign(:current_stream_idx, new_idx)
       |> assign(:active_model, model)
       |> assign(:all_classes, classes)
       |> assign(:selected_classes, selected)
       |> assign(:matched_class_ids, matched)}
    end
  end

  @impl true
  def handle_event("save_global", params, socket) do
    gateway_url =
      (params["gateway_url"] || get_in(params, ["config", "gateway_url"]) || socket.assigns.gateway_url || "")
      |> String.trim()

    alert_callback_url = Application.fetch_env!(:web, :alert_callback_url)

    alert_cooldown_sec =
      (params["alert_cooldown_sec"] || get_in(params, ["config", "alert_cooldown_sec"]) || socket.assigns.alert_cooldown_sec || "1")
      |> String.trim()

    alert_timeout_sec =
      (params["alert_timeout_sec"] || get_in(params, ["config", "alert_timeout_sec"]) || socket.assigns.alert_timeout_sec || "3")
      |> String.trim()

    raw_streams =
      parse_streams(
        params["streams"] || get_in(params, ["config", "streams"]),
        socket.assigns.config_streams
      )

    raw_class_cooldowns =
      params["class_cooldowns"] ||
        get_in(params, ["config", "class_cooldowns"]) ||
        %{}

    parsed_active_cooldowns =
      Enum.reduce(raw_class_cooldowns, %{}, fn {k, v}, acc ->
        case Integer.parse(to_string(v)) do
          {n, _} when n >= 1 -> Map.put(acc, to_string(k), n)
          _ -> acc
        end
      end)

    case validate_streams(raw_streams) do
      {:error, reason} ->
        {:noreply, put_flash(socket, :error, reason)}

      :ok ->
        Settings.set_gateway_url(gateway_url)
        Settings.set_alert_cooldown_sec(alert_cooldown_sec)
        Settings.set_alert_timeout_sec(alert_timeout_sec)

        existing_models =
          Streams.list_streams()
          |> Map.new(fn st -> {st.stream_id, st.model || ""} end)

        active_idx = socket.assigns.current_stream_idx

        updated_streams =
          raw_streams
          |> Enum.with_index()
          |> Enum.map(fn {s, idx} ->
            sid = s[:stream_id] || s["stream_id"] || ""
            submitted_model = s[:model] || s["model"] || ""

            model =
              if submitted_model == "" and socket.assigns.all_models == [] do
                Map.get(existing_models, sid, "")
              else
                submitted_model
              end
            classes_for_this =
              cond do
                is_list(s[:selected_classes]) -> s[:selected_classes]
                is_list(s["selected_classes"]) -> s["selected_classes"]
                true -> Web.ModelLoader.default_classes_for_model(model)
              end
            current_zone = s[:zone_config] || s["zone_config"]

            base_cooldowns =
              cond do
                is_map(s[:target_cooldowns]) -> s[:target_cooldowns]
                is_map(s["target_cooldowns"]) -> s["target_cooldowns"]
                true ->
                  case Jason.decode(current_zone || "{}") do
                    {:ok, %{"target_cooldowns" => tc}} when is_map(tc) -> tc
                    _ -> %{}
                  end
              end

            cooldowns_for_this =
              if is_integer(active_idx) and idx == active_idx and map_size(parsed_active_cooldowns) > 0 do
                Map.merge(base_cooldowns, parsed_active_cooldowns)
              else
                base_cooldowns
              end

            new_zone =
              case Jason.decode(current_zone || "{}") do
                {:ok, m} when is_map(m) ->
                  m
                  |> Map.put("model", model)
                  |> Map.put("target_classes", classes_for_this)
                  |> Map.put("target_cooldowns", cooldowns_for_this)
                  |> Map.put("enabled", s[:enabled])
                  |> Jason.encode!()

                _ ->
                  Jason.encode!(%{
                    "model" => model,
                    "target_classes" => classes_for_this,
                    "target_cooldowns" => cooldowns_for_this,
                    "enabled" => s[:enabled]
                  })
              end

            s
            |> Map.put(:model, model)
            |> Map.put(:selected_classes, classes_for_this)
            |> Map.put(:target_cooldowns, cooldowns_for_this)
            |> Map.put(:zone_config, new_zone)
            |> Map.put(:plc_config, encode_plc_config(s[:plc] || s["plc"], s[:plc_config] || s["plc_config"]))
          end)

        case Streams.replace_all_streams(updated_streams) do
          {:ok, saved_streams} ->
            Web.Plc.sync_channels(saved_streams)
            pid = self()

            Task.start(fn ->
              res =
                DataSync.sync_to_gateway(
                  gateway_url,
                  saved_streams,
                  alert_callback_url,
                  alert_cooldown_sec,
                  alert_timeout_sec
                )

              send(pid, {:gateway_sync_result, res})
            end)

            normalized_saved = Enum.map(saved_streams, &normalize_stream/1)
            current_idx =
              if is_integer(socket.assigns.current_stream_idx) do
                max(0, min(socket.assigns.current_stream_idx, length(normalized_saved) - 1))
              else
                nil
              end
            current_stream = if is_integer(current_idx), do: Enum.at(normalized_saved, current_idx), else: nil
            active_model = (current_stream && current_stream.model) || (if is_nil(current_idx), do: "", else: socket.assigns.active_model)
            selected_classes =
              cond do
                current_stream && is_list(current_stream.selected_classes) ->
                  current_stream.selected_classes

                is_nil(current_idx) ->
                  []

                true ->
                  socket.assigns.selected_classes
              end

            classes = if active_model != "", do: Web.ModelLoader.classes_for_model(active_model), else: []
            matched = compute_matched_ids(classes, socket.assigns.class_search)

            gateway_status =
              if gateway_url == "" do
                :unconfigured
              else
                send(self(), :async_load_remote_models)
                :checking
              end

            all_models = if gateway_url == "", do: [], else: socket.assigns.all_models

            {:noreply,
             socket
             |> assign(:gateway_url, gateway_url)
             |> assign(:gateway_status, gateway_status)
             |> assign(:all_models, all_models)
             |> assign(:alert_callback_url, alert_callback_url)
             |> assign(:alert_cooldown_sec, alert_cooldown_sec)
             |> assign(:alert_timeout_sec, alert_timeout_sec)
             |> assign(:config_streams, normalized_saved)
             |> assign(:current_stream_idx, current_idx)
             |> assign(:active_panel, socket.assigns[:active_panel] || :classes)
             |> assign(:active_model, active_model)
             |> assign(:all_classes, classes)
             |> assign(:selected_classes, selected_classes)
             |> assign(:matched_class_ids, matched)
             |> put_flash(:info, "正在应用配置...")}

          {:error, db_err} ->
            {:noreply, put_flash(socket, :error, "应用失败: #{inspect(db_err)}")}
        end
    end
  end

  @impl true
  def handle_event("update_class_cooldown", params, socket) do
    class_id =
      params["class_id"] ||
        case params["_target"] do
          ["class_cooldowns", id] -> id
          ["config", "class_cooldowns", id] -> id
          _ -> nil
        end

    val =
      params["value"] ||
        (is_binary(class_id) && get_in(params, ["class_cooldowns", class_id])) ||
        (is_binary(class_id) && get_in(params, ["config", "class_cooldowns", class_id]))

    idx = socket.assigns.current_stream_idx

    if is_binary(class_id) and class_id != "" and not is_nil(val) and is_integer(idx) and idx >= 0 and
         idx < length(socket.assigns.config_streams) do
      stream = Enum.at(socket.assigns.config_streams, idx)
      current_cooldowns = stream[:target_cooldowns] || %{}

      parsed_sec =
        case Integer.parse(String.trim(to_string(val))) do
          {n, _} when n >= 1 -> n
          _ -> Map.get(current_cooldowns, class_id, Map.get(current_cooldowns, to_string(class_id), 1))
        end

      updated_cooldowns = Map.put(current_cooldowns, class_id, parsed_sec)

      current_zone = stream[:zone_config] || stream["zone_config"]
      new_zone =
        case Jason.decode(current_zone || "{}") do
          {:ok, m} when is_map(m) ->
            m
            |> Map.put("target_cooldowns", updated_cooldowns)
            |> Jason.encode!()

          _ ->
            Jason.encode!(%{"target_cooldowns" => updated_cooldowns})
        end

      updated_stream =
        stream
        |> Map.put(:target_cooldowns, updated_cooldowns)
        |> Map.put(:zone_config, new_zone)

      updated_streams = List.replace_at(socket.assigns.config_streams, idx, updated_stream)

      {:noreply, assign(socket, :config_streams, updated_streams)}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("connect_gateway", _params, socket) do
    gateway_url = to_string(socket.assigns.gateway_url || "") |> String.trim()

    cond do
      gateway_url == "" ->
        Settings.set_gateway_url("")

        {:noreply,
         socket
         |> assign(:gateway_url, "")
         |> assign(:gateway_status, :unconfigured)
         |> assign(:all_models, [])
         |> put_flash(:error, "请先填写网关地址")}

      not (String.starts_with?(gateway_url, "http://") or String.starts_with?(gateway_url, "https://")) ->
        {:noreply, put_flash(socket, :error, "请输入以 http:// 或 https:// 开头的网关地址")}

      true ->
        Settings.set_gateway_url(gateway_url)
        send(self(), :async_load_remote_models)

        {:noreply,
         socket
         |> assign(:gateway_url, gateway_url)
         |> assign(:gateway_status, :checking)}
    end
  end

  @impl true
  def handle_event("stream_connected_state", _params, socket) do
    {:noreply, socket}
  end

  @impl true
  def handle_info(:async_load_remote_models, socket) do
    gateway_url = socket.assigns.gateway_url
    parent = self()

    Task.start(fn ->
      result = Web.ModelLoader.load_available_models_with_status(gateway_url)
      send(parent, {:remote_models_loaded, result})
    end)

    {:noreply, socket}
  end

  @impl true
  def handle_info({:remote_models_loaded, {status, remote_models}}, socket) do
    gateway_status =
      cond do
        String.trim(socket.assigns.gateway_url) == "" -> :unconfigured
        status == :ok -> :connected
        true -> :error
      end

    socket = assign(socket, :gateway_status, gateway_status)

    if is_list(remote_models) and remote_models != [] and remote_models != socket.assigns.all_models do
      current_idx = socket.assigns.current_stream_idx
      streams = socket.assigns.config_streams
      current_stream = if is_integer(current_idx), do: Enum.at(streams, current_idx), else: nil
      active_model = (current_stream && (current_stream[:model] || current_stream["model"])) || socket.assigns.active_model
      classes = if active_model != "", do: Web.ModelLoader.classes_for_model(active_model), else: []
      selected = (current_stream && (current_stream[:selected_classes] || current_stream["selected_classes"])) || (if active_model != "", do: Web.ModelLoader.default_classes_for_model(active_model), else: [])
      matched = compute_matched_ids(classes, socket.assigns.class_search)

      {:noreply,
       socket
       |> assign(:all_models, remote_models)
       |> assign(:all_classes, classes)
       |> assign(:selected_classes, selected)
       |> assign(:matched_class_ids, matched)}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_info({:gateway_sync_result, {:ok, _}}, socket) do
    {:noreply,
     socket
     |> assign(:gateway_status, :connected)
     |> schedule_clear_flash(2500)
     |> put_flash(:info, "应用成功")}
  end

  def handle_info({:gateway_sync_result, {:error, sync_err}}, socket) do
    new_status = if String.trim(socket.assigns.gateway_url) == "", do: :unconfigured, else: :error

    {:noreply,
     socket
     |> assign(:gateway_status, new_status)
     |> schedule_clear_flash(4000)
     |> put_flash(:error, "同步失败: #{sync_err}")}
  end

  def handle_info(:clear_flash, socket) do
    {:noreply, socket |> assign(:flash_timer, nil) |> clear_flash()}
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  defp schedule_clear_flash(socket, ms) do
    if timer = socket.assigns[:flash_timer] do
      Process.cancel_timer(timer)
    end

    timer = Process.send_after(self(), :clear_flash, ms)
    assign(socket, :flash_timer, timer)
  end

  defp validate_streams([]), do: {:error, "请至少保留一路流"}

  defp validate_streams(streams) do
    Enum.reduce_while(streams, {MapSet.new(), :ok}, fn stream, {seen, _} ->
      id = String.trim(to_string(stream.stream_id || ""))
      url = String.trim(to_string(stream.rtsp_url || ""))

      cond do
        id == "" ->
          {:halt, {:error, "流标识不能为空"}}

        not Regex.match?(~r/^[a-zA-Z0-9_\-]+$/, id) ->
          {:halt, {:error, "流标识 [#{id}] 格式不合法：仅允许英文、数字、下划线及短横线组合，不允许中文及特殊字符"}}

        MapSet.member?(seen, id) ->
          {:halt, {:error, "流标识重复: #{id}"}}

        url == "" ->
          {:halt, {:error, "rtsp 流地址不能为空"}}

        true ->
          case validate_stream_plc(id, stream) do
            :ok -> {:cont, {MapSet.put(seen, id), :ok}}
            {:error, reason} -> {:halt, {:error, reason}}
          end
      end
    end)
    |> case do
      {_, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp validate_stream_plc(id, stream) do
    plc = stream[:plc] || stream["plc"] || %{}
    enabled = Map.get(plc, :enabled, Map.get(plc, "enabled", false)) in [true, "true"]
    protocol = to_string(Map.get(plc, :protocol, Map.get(plc, "protocol", "")) || "")

    if enabled and protocol == "s7" do
      data_type = to_string(Map.get(plc, :data_type, Map.get(plc, "data_type", "byte")) || "byte")
      raw_val = to_string(Map.get(plc, :write_value, Map.get(plc, "write_value", "")) || "") |> String.trim()
      validate_s7_write_value(id, data_type, raw_val)
    else
      :ok
    end
  end

  defp validate_s7_write_value(id, "real", raw_val) do
    case Float.parse(raw_val) do
      {_, ""} -> :ok
      _ -> {:error, "通道 [#{id}] S7 real 写入值 [#{raw_val}] 必须为有效数字"}
    end
  end

  defp validate_s7_write_value(id, data_type, raw_val) when data_type in ["byte", "word", "dword"] do
    {min_v, max_v} =
      case data_type do
        "byte" -> {0, 255}
        "word" -> {0, 65_535}
        "dword" -> {0, 4_294_967_295}
      end

    case Integer.parse(raw_val) do
      {n, ""} when n >= min_v and n <= max_v ->
        :ok

      {n, ""} ->
        {:error, "通道 [#{id}] S7 #{data_type} 写入值 [#{n}] 超出范围（允许 #{min_v}~#{max_v}）"}

      _ ->
        {:error, "通道 [#{id}] S7 #{data_type} 写入值 [#{raw_val}] 必须为 #{min_v}~#{max_v} 的整数"}
    end
  end

  defp validate_s7_write_value(_id, _other, _raw_val), do: :ok

  defp parse_streams(nil, current), do: current

  defp parse_streams(map, current) when is_map(map) do
    map
    |> Enum.sort_by(fn {k, _} ->
      case Integer.parse(to_string(k)) do
        {n, _} -> n
        _ -> 0
      end
    end)
    |> Enum.map(fn {idx_str, attrs} ->
      idx =
        case Integer.parse(to_string(idx_str)) do
          {n, _} -> n
          _ -> 0
        end

      orig = Enum.at(current, idx) || %{}
      orig_model = orig[:model] || orig["model"] || ""

      new_model =
        case attrs["model"] || attrs[:model] do
          nil -> orig_model
          val -> to_string(val || "")
        end

      selected_classes =
        cond do
          to_string(new_model) != to_string(orig_model) ->
            Web.ModelLoader.default_classes_for_model(new_model)

          is_list(orig[:selected_classes]) ->
            orig[:selected_classes]

          is_list(orig["selected_classes"]) ->
            orig["selected_classes"]

          true ->
            Web.ModelLoader.default_classes_for_model(new_model)
        end

      stream_id = attrs["stream_id"] || attrs[:stream_id] || orig[:stream_id] || orig["stream_id"] || ""
      rtsp_url = attrs["rtsp_url"] || attrs[:rtsp_url] || orig[:rtsp_url] || orig["rtsp_url"] || ""

      enabled =
        cond do
          Map.has_key?(attrs, "enabled") ->
            attrs["enabled"] not in [false, "false", 0, "0"]

          Map.has_key?(attrs, :enabled) ->
            attrs[:enabled] not in [false, "false", 0, "0"]

          Map.has_key?(orig, :enabled) ->
            orig[:enabled] not in [false, "false", 0, "0"]

          true ->
            false
        end

      pos = orig[:position] || orig["position"] || (idx + 1)
      title = orig[:title] || orig["title"] || "通道 #{pos}: #{stream_id}"
      zone = orig[:zone_config] || orig["zone_config"]

      {plc, plc_config} =
        case attrs["plc"] || attrs[:plc] do
          plc_map when is_map(plc_map) ->
            normalized_plc = normalize_plc_map(plc_map)
            {normalized_plc, Jason.encode!(normalized_plc)}

          _ ->
            orig_plc = orig[:plc] || orig["plc"] || decode_plc_config(orig[:plc_config] || orig["plc_config"])
            orig_plc_cfg = orig[:plc_config] || orig["plc_config"]
            {orig_plc, orig_plc_cfg}
        end

      target_cooldowns =
        cond do
          orig[:target_cooldowns] && is_map(orig[:target_cooldowns]) -> orig[:target_cooldowns]
          orig["target_cooldowns"] && is_map(orig["target_cooldowns"]) -> orig["target_cooldowns"]
          is_binary(zone) && zone != "" ->
            case Jason.decode(zone) do
              {:ok, %{"target_cooldowns" => tc}} when is_map(tc) -> tc
              _ -> %{}
            end
          true -> %{}
        end

      %{
        stream_id: to_string(stream_id),
        rtsp_url: to_string(rtsp_url),
        title: to_string(title),
        enabled: enabled,
        position: pos,
        model: to_string(new_model),
        selected_classes: selected_classes,
        target_cooldowns: target_cooldowns,
        zone_config: zone,
        plc: plc,
        plc_config: plc_config
      }
    end)
  end

  defp parse_streams(list, _) when is_list(list), do: Enum.map(list, &normalize_stream/1)

  defp normalize_stream(%Web.Orm.Entity.Stream{} = s) do
    model = to_string(s.model || "")

    selected_classes =
      case Jason.decode(s.zone_config || "{}") do
        {:ok, %{"target_classes" => tc}} when is_list(tc) ->
          tc

        _ ->
          Web.ModelLoader.default_classes_for_model(model)
      end

    target_cooldowns =
      case Jason.decode(s.zone_config || "{}") do
        {:ok, %{"target_cooldowns" => tc}} when is_map(tc) -> tc
        _ -> %{}
      end

    %{
      stream_id: s.stream_id,
      rtsp_url: s.rtsp_url,
      title: s.title || "通道 #{s.position}: #{s.stream_id}",
      enabled: s.enabled,
      position: s.position,
      model: model,
      selected_classes: selected_classes,
      target_cooldowns: target_cooldowns,
      zone_config: s.zone_config,
      plc: decode_plc_config(s.plc_config),
      plc_config: s.plc_config
    }
  end

  defp normalize_stream(map) when is_map(map) do
    id =
      cond do
        Map.has_key?(map, "stream_id") -> map["stream_id"]
        Map.has_key?(map, :stream_id) -> map[:stream_id]
        Map.has_key?(map, "id") -> map["id"]
        Map.has_key?(map, :id) -> map[:id]
        true -> ""
      end

    url =
      cond do
        Map.has_key?(map, "rtsp_url") -> map["rtsp_url"]
        Map.has_key?(map, :rtsp_url) -> map[:rtsp_url]
        Map.has_key?(map, "url") -> map["url"]
        Map.has_key?(map, :url) -> map[:url]
        true -> ""
      end

    pos = Map.get(map, "position") || Map.get(map, :position) || 1
    title = Map.get(map, "title") || Map.get(map, :title) || "通道: #{id}"
    raw_model = Map.get(map, "model") || Map.get(map, :model) || ""
    model = to_string(raw_model)

    enabled =
      cond do
        Map.has_key?(map, "enabled") ->
          val = map["enabled"]
          val not in [false, "false", 0, "0"]

        Map.has_key?(map, :enabled) ->
          val = map[:enabled]
          val not in [false, "false", 0, "0"]

        true ->
          true
      end

    zone = Map.get(map, :zone_config) || Map.get(map, "zone_config")

    selected_classes =
      cond do
        Map.has_key?(map, :selected_classes) && is_list(map[:selected_classes]) ->
          map[:selected_classes]

        Map.has_key?(map, "selected_classes") && is_list(map["selected_classes"]) ->
          map["selected_classes"]

        is_binary(zone) && zone != "" ->
          case Jason.decode(zone) do
            {:ok, %{"target_classes" => tc}} when is_list(tc) ->
              tc

            _ ->
              Web.ModelLoader.default_classes_for_model(model)
          end

        true ->
          Web.ModelLoader.default_classes_for_model(model)
      end

    target_cooldowns =
      cond do
        Map.has_key?(map, :target_cooldowns) && is_map(map[:target_cooldowns]) ->
          map[:target_cooldowns]

        Map.has_key?(map, "target_cooldowns") && is_map(map["target_cooldowns"]) ->
          map["target_cooldowns"]

        is_binary(zone) && zone != "" ->
          case Jason.decode(zone) do
            {:ok, %{"target_cooldowns" => tc}} when is_map(tc) -> tc
            _ -> %{}
          end

        true ->
          %{}
      end

    plc_config = Map.get(map, :plc_config) || Map.get(map, "plc_config")
    plc = Map.get(map, :plc) || Map.get(map, "plc") || decode_plc_config(plc_config)

    %{
      stream_id: to_string(id),
      rtsp_url: to_string(url),
      title: to_string(title),
      enabled: enabled,
      position: pos,
      model: to_string(model),
      selected_classes: selected_classes,
      target_cooldowns: target_cooldowns,
      zone_config: zone,
      plc: plc,
      plc_config: encode_plc_config(plc, plc_config)
    }
  end

  defp normalize_plc_map(plc_map) when is_map(plc_map) do
    normalized =
      plc_map
      |> Enum.reduce(%{}, fn {k, v}, acc ->
        key = to_string(k)
        val = if key == "enabled", do: v not in [false, "false", 0, "0", nil, ""], else: to_string(v || "")
        Map.put(acc, key, val)
      end)

    if normalized["protocol"] in ["none", ""] do
      Map.put(normalized, "enabled", false)
    else
      Map.put_new(normalized, "enabled", true)
    end
  end

  defp decode_plc_config(str) when is_binary(str) and str != "" do
    case Jason.decode(str) do
      {:ok, map} when is_map(map) -> map
      _ -> %{}
    end
  end

  defp decode_plc_config(_), do: %{}

  defp encode_plc_config(plc_map, _existing) when is_map(plc_map) and map_size(plc_map) > 0 do
    plc_map |> normalize_plc_map() |> Jason.encode!()
  end

  defp encode_plc_config(_plc_map, existing) when is_binary(existing) and existing != "", do: existing
  defp encode_plc_config(_, _), do: nil

  defp compute_matched_ids(_classes, ""), do: MapSet.new()

  defp compute_matched_ids(classes, query) when is_binary(query) do
    q = String.downcase(String.trim(query))

    if q == "" do
      MapSet.new()
    else
      classes
      |> Enum.filter(fn cls ->
        String.contains?(String.downcase(cls.name), q) or
          String.contains?(String.downcase(cls.code), q) or
          String.contains?(String.downcase(cls.tag), q)
      end)
      |> Enum.map(& &1.id)
      |> MapSet.new()
    end
  end
end
