defmodule WebWeb.ConfigLive do
  use WebWeb, :live_view
  require Logger

  alias Web.Orm.Query.PlcDevices
  alias Web.Orm.Query.Rules
  alias Web.Orm.Query.Settings
  alias Web.Orm.Query.Streams
  alias Web.DataSync

  @impl true
  def mount(params, _session, socket) do
    gateway_url = Settings.get_gateway_url() || ""
    all_models = Web.ModelLoader.load_model_label_info()
    plc_devices = PlcDevices.list_devices()
    all_rules = Rules.list_rules()

    if connected?(socket) and is_binary(gateway_url) and String.trim(gateway_url) != "" do
      send(self(), :async_load_remote_models)
    end

    streams =
      Streams.list_streams()
      |> Enum.map(&normalize_stream/1)

    socket =
      socket
      |> assign(:page_title, "配置")
      |> assign(:active_tab, :config)
      |> assign(:ui_locked, Settings.ui_locked?())
      |> assign(:gateway_url, gateway_url)
      |> assign(
        :gateway_status,
        if(String.trim(gateway_url) == "", do: :unconfigured, else: :checking)
      )
      |> assign(:alert_callback_url, Application.fetch_env!(:web, :alert_callback_url))
      |> assign(:alert_timeout_sec, Settings.get_alert_timeout_sec() || "3")
      |> assign(:config_streams, streams)
      |> assign(:saved_stream_ids, Enum.map(streams, & &1.stream_id))
      |> assign(:current_stream_idx, nil)
      |> assign(:active_panel, :classes)
      |> assign(:classes_expanded, false)
      |> assign(:all_models, all_models)
      |> assign(:plc_devices, plc_devices)
      |> assign(:all_rules, all_rules)
      |> assign(:behavior_rows, [])
      |> assign(:pending_bind_rule_id, "")
      |> assign(:pending_bind_operation_id, "")
      |> assign(:active_model, "")
      |> assign(:all_classes, [])
      |> assign(:selected_classes, [])
      |> assign(:class_search, "")
      |> assign(:matched_class_ids, MapSet.new())
      |> assign(:flash_timer, nil)
      |> apply_stream_panel_params(params)

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply, apply_stream_panel_params(socket, params)}
  end

  @impl true
  def handle_event("select_stream_to_config", %{"index" => idx_str} = params, socket) do
    idx =
      case Integer.parse(idx_str) do
        {n, _} -> max(0, min(n, length(socket.assigns.config_streams) - 1))
        _ -> 0
      end

    panel =
      case params["panel"] do
        p when p in ["behavior", "plc", "rules"] -> "behavior"
        _ -> "classes"
      end

    stream = Enum.at(socket.assigns.config_streams, idx)
    stream_id = (stream && stream.stream_id) || ""

    {:noreply,
     push_patch(socket,
       to: ~p"/config?stream=#{stream_id}&panel=#{panel}",
       replace: true
     )}
  end

  @impl true
  def handle_event("switch_model_tab", %{"model" => target_model}, socket) do
    idx = socket.assigns.current_stream_idx
    streams = socket.assigns.config_streams

    if is_integer(idx) and idx >= 0 and idx < length(streams) do
      cur_model = to_string(socket.assigns.active_model || "")
      cur_selected = socket.assigns.selected_classes || []

      updated_streams =
        List.update_at(streams, idx, fn s ->
          cache = s[:model_classes_cache] || %{}
          cur_valid = MapSet.new(Enum.map(Web.ModelLoader.classes_for_model(cur_model), & &1.id))
          cur_filtered = Enum.filter(cur_selected, &MapSet.member?(cur_valid, &1))
          new_cache = if cur_model != "", do: Map.put(cache, cur_model, cur_filtered), else: cache
          Map.put(s, :model_classes_cache, new_cache)
        end)

      stream = Enum.at(updated_streams, idx)
      cache = stream[:model_classes_cache] || %{}
      classes = Web.ModelLoader.classes_for_model(target_model)
      target_valid = MapSet.new(Enum.map(classes, & &1.id))
      selected =
        cache
        |> Map.get(target_model, Web.ModelLoader.default_classes_for_model(target_model))
        |> Enum.filter(&MapSet.member?(target_valid, &1))
      matched = compute_matched_ids(classes, socket.assigns.class_search)

      {:noreply,
       socket
       |> assign(:config_streams, updated_streams)
       |> assign(:active_model, target_model)
       |> assign(:all_classes, classes)
       |> assign(:selected_classes, selected)
       |> assign(:matched_class_ids, matched)}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("toggle_stream_model", %{"model" => toggle_model}, socket) do
    idx = socket.assigns.current_stream_idx
    streams = socket.assigns.config_streams

    if is_integer(idx) and idx >= 0 and idx < length(streams) do
      cur_model = to_string(socket.assigns.active_model || "")
      cur_selected = socket.assigns.selected_classes || []

      updated_streams =
        List.update_at(streams, idx, fn s ->
          cache = s[:model_classes_cache] || %{}
          cur_valid = MapSet.new(Enum.map(Web.ModelLoader.classes_for_model(cur_model), & &1.id))
          cur_filtered = Enum.filter(cur_selected, &MapSet.member?(cur_valid, &1))
          cache = if cur_model != "", do: Map.put(cache, cur_model, cur_filtered), else: cache
          enabled = parse_models(s.model)

          {new_enabled, cache} =
            if toggle_model in enabled do
              # 取消勾选检测类型时，清空该模型下的全部类别
              {List.delete(enabled, toggle_model), Map.put(cache, toggle_model, [])}
            else
              # 勾选检测类型时，自动全选该模型下的全部类别
              all_ids = Enum.map(Web.ModelLoader.classes_for_model(toggle_model), & &1.id)
              {enabled ++ [toggle_model], Map.put(cache, toggle_model, all_ids)}
            end

          new_model_str = join_models(new_enabled)
          union_classes =
            new_enabled
            |> Enum.flat_map(fn mid ->
              valid = MapSet.new(Enum.map(Web.ModelLoader.classes_for_model(mid), & &1.id))
              cache |> Map.get(mid, []) |> Enum.filter(&MapSet.member?(valid, &1))
            end)
            |> Enum.uniq()

          s
          |> Map.put(:model, new_model_str)
          |> Map.put(:model_classes_cache, cache)
          |> Map.put(:selected_classes, union_classes)
        end)

      stream = Enum.at(updated_streams, idx)
      enabled = parse_models(stream.model)
      next_active =
        cond do
          toggle_model in enabled -> toggle_model
          cur_model in enabled -> cur_model
          true -> cur_model
        end

      cache = stream[:model_classes_cache] || %{}
      classes = Web.ModelLoader.classes_for_model(next_active)
      next_valid = MapSet.new(Enum.map(classes, & &1.id))
      selected = cache |> Map.get(next_active, []) |> Enum.filter(&MapSet.member?(next_valid, &1))
      matched = compute_matched_ids(classes, socket.assigns.class_search)

      {:noreply,
       socket
       |> assign(:config_streams, updated_streams)
       |> assign(:active_model, next_active)
       |> assign(:all_classes, classes)
       |> assign(:selected_classes, selected)
       |> assign(:matched_class_ids, matched)}
    else
      {:noreply, socket}
    end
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

    pending_bind_rule_id =
      Map.get(params, "bind_rule_id") || socket.assigns[:pending_bind_rule_id] || ""

    pending_bind_operation_id =
      Map.get(params, "bind_operation_id") || socket.assigns[:pending_bind_operation_id] || ""

    socket =
      case params["bindings"] do
        bindings_map when is_map(bindings_map) ->
          sync_behavior_rows_from_params(socket, bindings_map)

        _ ->
          socket
      end

    {:noreply,
     socket
     |> assign(:gateway_url, params["gateway_url"] || get_in(params, ["config", "gateway_url"]) || socket.assigns.gateway_url)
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
     |> assign(:matched_class_ids, matched_ids)
     |> assign(:pending_bind_rule_id, pending_bind_rule_id)
     |> assign(:pending_bind_operation_id, pending_bind_operation_id)}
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
    current_tab_sel = socket.assigns.selected_classes || []

    updated_tab_classes =
      if class_id in current_tab_sel do
        List.delete(current_tab_sel, class_id)
      else
        current_tab_sel ++ [class_id]
      end

    {:noreply, apply_active_tab_classes(socket, updated_tab_classes)}
  end

  @impl true
  def handle_event("select_all_classes", _params, socket) do
    all = Enum.map(socket.assigns.all_classes, & &1.id)
    {:noreply, apply_active_tab_classes(socket, all)}
  end

  @impl true
  def handle_event("clear_all_classes", _params, socket) do
    {:noreply, apply_active_tab_classes(socket, [])}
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
      rtsp_url: "",
      title: "通道 #{next_idx}: #{new_id}",
      enabled: false,
      position: next_idx,
      model: "",
      selected_classes: [],
      target_cooldowns: %{},
      zone_config: nil,
      plc: %{},
      plc_config: nil
    }

    updated_streams = current_streams ++ [new_stream]
    new_idx = length(updated_streams) - 1

    {:noreply,
     socket
     |> assign(:config_streams, updated_streams)
     |> assign(:current_stream_idx, new_idx)
     |> assign(:active_model, "")
     |> assign(:all_classes, [])
     |> assign(:selected_classes, [])
     |> assign(:matched_class_ids, MapSet.new())}
  end

  @impl true
  def handle_event("remove_stream", %{"index" => idx_str} = params, socket) do
    idx = String.to_integer(idx_str)
    streams =
      parse_streams(
        params["streams"] || get_in(params, ["config", "streams"]),
        socket.assigns.config_streams
      )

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

  @impl true
  def handle_event("save_global", params, socket) do
    gateway_url =
      (params["gateway_url"] || get_in(params, ["config", "gateway_url"]) || socket.assigns.gateway_url || "")
      |> String.trim()

    alert_callback_url = Application.fetch_env!(:web, :alert_callback_url)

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

            base_cache =
              cond do
                is_map(s[:model_classes_cache]) -> s[:model_classes_cache]
                is_map(s["model_classes_cache"]) -> s["model_classes_cache"]
                true ->
                  case Jason.decode(current_zone || "{}") do
                    {:ok, %{"model_classes_cache" => mc}} when is_map(mc) -> mc
                    _ -> %{}
                  end
              end

            model_list = parse_models(model)
            cur_active_model = to_string(socket.assigns.active_model || "")

            cache_for_this =
              cond do
                is_integer(active_idx) and idx == active_idx and cur_active_model != "" ->
                  Map.put(base_cache, cur_active_model, socket.assigns.selected_classes || [])

                length(model_list) == 1 ->
                  Map.put(base_cache, hd(model_list), classes_for_this)

                true ->
                  base_cache
              end

            effective_classes =
              if length(model_list) > 1 do
                model_list
                |> Enum.flat_map(fn mid -> Map.get(cache_for_this, mid, []) end)
                |> Enum.uniq()
              else
                mid = List.first(model_list)
                if mid, do: Map.get(cache_for_this, mid, classes_for_this), else: classes_for_this
              end

            model = join_models(model_list)

            new_zone =
              case Jason.decode(current_zone || "{}") do
                {:ok, m} when is_map(m) ->
                  m
                  |> Map.put("model", model)
                  |> Map.put("target_classes", effective_classes)
                  |> Map.put("model_classes_cache", cache_for_this)
                  |> Map.put("target_cooldowns", cooldowns_for_this)
                  |> Map.put("enabled", s[:enabled])
                  |> Jason.encode!()

                _ ->
                  Jason.encode!(%{
                    "model" => model,
                    "target_classes" => effective_classes,
                    "model_classes_cache" => cache_for_this,
                    "target_cooldowns" => cooldowns_for_this,
                    "enabled" => s[:enabled]
                  })
              end

            s
            |> Map.put(:model, model)
            |> Map.put(:selected_classes, effective_classes)
            |> Map.put(:model_classes_cache, cache_for_this)
            |> Map.put(:target_cooldowns, cooldowns_for_this)
            |> Map.put(:zone_config, new_zone)
            |> Map.put(:plc_config, encode_plc_config(s[:plc] || s["plc"], s[:plc_config] || s["plc_config"]))
          end)

        old_streams = Streams.list_streams()
        old_by_id = Map.new(old_streams, fn s -> {s.id, s.stream_id} end)
        old_by_idx = old_streams |> Enum.with_index() |> Map.new(fn {s, i} -> {i, s.stream_id} end)

        renames =
          updated_streams
          |> Enum.with_index()
          |> Enum.reduce([], fn {s, idx}, acc ->
            old_sid =
              case s[:id] || s["id"] do
                nil -> Map.get(old_by_idx, idx)
                id -> Map.get(old_by_id, id) || Map.get(old_by_idx, idx)
              end

            new_sid = to_string(s[:stream_id] || s["stream_id"] || "") |> String.trim()

            if is_binary(old_sid) and old_sid != "" and new_sid != "" and old_sid != new_sid do
              [{old_sid, new_sid} | acc]
            else
              acc
            end
          end)
          |> Enum.uniq()

        case Streams.replace_all_streams(updated_streams) do
          {:ok, saved_streams} ->
            Enum.each(renames, fn {old_sid, new_sid} ->
              import Ecto.Query

              Web.Repo.update_all(
                from(r in Web.Orm.Entity.Rule, where: r.stream_id == ^old_sid),
                set: [stream_id: new_sid]
              )
            end)

            all_rules = Rules.list_rules()
            Web.Plc.sync_channels(saved_streams)
            pid = self()

            Task.start(fn ->
              res =
                DataSync.sync_to_gateway(
                  gateway_url,
                  saved_streams,
                  alert_callback_url,
                  0,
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
            enabled_for_current = if current_stream, do: parse_models(current_stream.model), else: []
            prev_tab = to_string(socket.assigns.active_model || "")
            active_model =
              cond do
                is_nil(current_idx) -> ""
                prev_tab != "" and prev_tab in enabled_for_current -> prev_tab
                enabled_for_current != [] -> List.first(enabled_for_current)
                prev_tab != "" and not String.contains?(prev_tab, ",") -> prev_tab
                true -> ""
              end

            classes = if active_model != "", do: Web.ModelLoader.classes_for_model(active_model), else: []
            valid_ids = MapSet.new(Enum.map(classes, & &1.id))
            cache_for_current = (current_stream && current_stream[:model_classes_cache]) || %{}

            selected_classes =
              cond do
                is_nil(current_idx) ->
                  []

                is_list(Map.get(cache_for_current, active_model)) ->
                  cache_for_current |> Map.get(active_model, []) |> Enum.filter(&MapSet.member?(valid_ids, &1))

                current_stream && is_list(current_stream.selected_classes) ->
                  Enum.filter(current_stream.selected_classes, &MapSet.member?(valid_ids, &1))

                true ->
                  Enum.filter(socket.assigns.selected_classes || [], &MapSet.member?(valid_ids, &1))
              end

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
             |> assign(:alert_timeout_sec, alert_timeout_sec)
             |> assign(:config_streams, normalized_saved)
             |> assign(:saved_stream_ids, Enum.map(normalized_saved, & &1.stream_id))
             |> assign(:all_rules, all_rules)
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
  def handle_event("toggle_classes_expanded", _params, socket) do
    {:noreply, assign(socket, :classes_expanded, !Map.get(socket.assigns, :classes_expanded, false))}
  end

  @impl true
  def handle_event("toggle_lock", _params, socket) do
    new_locked = !socket.assigns.ui_locked
    Settings.set_ui_locked(new_locked)
    {:noreply, assign(socket, :ui_locked, new_locked)}
  end

  @impl true
  def handle_event("stream_connected_state", _params, socket) do
    {:noreply, socket}
  end

  @impl true
  def handle_event("add_behavior_row", _params, socket) do
    idx = socket.assigns.current_stream_idx
    stream = if is_integer(idx), do: Enum.at(socket.assigns.config_streams, idx), else: nil
    stream_rules = if stream, do: rules_for_stream(socket.assigns.all_rules, stream.stream_id), else: []
    plc_devices = socket.assigns.plc_devices || []

    cond do
      stream_rules == [] ->
        {:noreply, put_flash(socket, :error, "该通道暂无规则，请先前往规则页创建")}

      plc_devices == [] ->
        {:noreply, put_flash(socket, :error, "暂无 PLC 操作，请先前往 PLC 页添加")}

      true ->
        rows = socket.assigns[:behavior_rows] || []
        new_row = %{orig_rule_id: nil, orig_op_id: nil, rule_id: "", operation_id: ""}
        {:noreply, assign(socket, :behavior_rows, rows ++ [new_row])}
    end
  end

  @impl true
  def handle_event("remove_behavior_row", %{"idx" => idx_str}, socket) do
    row_idx = String.to_integer(idx_str)
    rows = socket.assigns[:behavior_rows] || []

    case Enum.at(rows, row_idx) do
      nil ->
        {:noreply, socket}

      row ->
        if is_binary(row.orig_rule_id) and row.orig_rule_id != "" and
             is_binary(row.orig_op_id) and row.orig_op_id != "" do
          remove_binding_from_db(row.orig_rule_id, row.orig_op_id)
        end

        updated_rows = List.delete_at(rows, row_idx)

        {:noreply,
         socket
         |> assign(:all_rules, Rules.list_rules())
         |> assign(:behavior_rows, updated_rows)}
    end
  end

  @impl true
  def handle_event("add_rule_plc_binding", params, socket) do
    rule_id = to_string(params["rule-id"] || socket.assigns[:pending_bind_rule_id] || "") |> String.trim()
    op_id = to_string(params["operation-id"] || socket.assigns[:pending_bind_operation_id] || "") |> String.trim()

    cond do
      rule_id == "" ->
        {:noreply, put_flash(socket, :error, "请先选择要绑定的规则")}

      op_id == "" ->
        {:noreply, put_flash(socket, :error, "请先选择要绑定的 PLC 操作")}

      true ->
        case Rules.get_rule(rule_id) do
          nil ->
            {:noreply, put_flash(socket, :error, "规则不存在")}

          rule ->
            actions = Rules.decode_then_actions(rule)

            if Enum.any?(actions, &plc_action_matches?(&1, op_id)) do
              {:noreply, put_flash(socket, :info, "规则 [#{rule.name}] 已绑定 PLC 操作 [#{op_id}]")}
            else
              new_actions = actions ++ [%{"type" => "plc_write", "operation_id" => op_id}]

              case Rules.update_rule(rule, %{then_actions: new_actions}) do
                {:ok, updated} ->
                  Web.Rules.Engine.reset_rule_state(updated.id)

                  {:noreply,
                   socket
                   |> assign(:all_rules, Rules.list_rules())
                   |> put_flash(:info, "已添加绑定：#{updated.name} → #{op_id}")}

                {:error, reason} ->
                  {:noreply, put_flash(socket, :error, "添加绑定失败: #{inspect(reason)}")}
              end
            end
        end
    end
  end

  @impl true
  def handle_event("remove_rule_plc_binding", %{"rule-id" => rule_id, "operation-id" => op_id}, socket) do
    case Rules.get_rule(rule_id) do
      nil ->
        {:noreply, put_flash(socket, :error, "规则不存在")}

      rule ->
        new_actions =
          rule
          |> Rules.decode_then_actions()
          |> Enum.reject(&plc_action_matches?(&1, op_id))

        case Rules.update_rule(rule, %{then_actions: new_actions}) do
          {:ok, updated} ->
            Web.Rules.Engine.reset_rule_state(updated.id)

            {:noreply,
             socket
             |> assign(:all_rules, Rules.list_rules())
             |> put_flash(:info, "已移除绑定：#{updated.name} → #{op_id}")}

          {:error, reason} ->
            {:noreply, put_flash(socket, :error, "移除绑定失败: #{inspect(reason)}")}
        end
    end
  end

  @impl true
  def handle_event("toggle_rule_plc_binding", %{"rule-id" => rule_id, "operation-id" => op_id}, socket) do
    case Rules.get_rule(rule_id) do
      nil ->
        {:noreply, put_flash(socket, :error, "规则不存在")}

      rule ->
        actions = Rules.decode_then_actions(rule)
        bound? = Enum.any?(actions, &plc_action_matches?(&1, op_id))

        new_actions =
          if bound? do
            Enum.reject(actions, &plc_action_matches?(&1, op_id))
          else
            actions ++ [%{"type" => "plc_write", "operation_id" => op_id}]
          end

        case Rules.update_rule(rule, %{then_actions: new_actions}) do
          {:ok, updated} ->
            Web.Rules.Engine.reset_rule_state(updated.id)
            action_label = if bound?, do: "已解绑", else: "已绑定"

            {:noreply,
             socket
             |> assign(:all_rules, Rules.list_rules())
             |> put_flash(:info, "规则 [#{updated.name}] #{action_label} PLC 操作 [#{op_id}]")}

          {:error, reason} ->
            {:noreply, put_flash(socket, :error, "更新绑定失败: #{inspect(reason)}")}
        end
    end
  end

  @impl true
  def handle_event("toggle_stream_rule", %{"id" => rule_id}, socket) do
    case Rules.get_rule(rule_id) do
      nil ->
        {:noreply, socket}

      rule ->
        case Rules.toggle_enabled(rule.id, !rule.enabled) do
          {:ok, updated} ->
            Web.Rules.Engine.reset_rule_state(updated.id)
            {:noreply, assign(socket, :all_rules, Rules.list_rules())}

          {:error, _} ->
            {:noreply, socket}
        end
    end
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
      enabled_for_current = if current_stream, do: parse_models(current_stream[:model] || current_stream["model"]), else: []
      prev_tab = to_string(socket.assigns.active_model || "")
      active_model =
        cond do
          prev_tab != "" and prev_tab in enabled_for_current -> prev_tab
          enabled_for_current != [] -> List.first(enabled_for_current)
          prev_tab != "" and not String.contains?(prev_tab, ",") -> prev_tab
          true -> ""
        end
      classes = if active_model != "", do: Web.ModelLoader.classes_for_model(active_model), else: []
      valid_ids = MapSet.new(Enum.map(classes, & &1.id))
      cache_for_current = (current_stream && (current_stream[:model_classes_cache] || current_stream["model_classes_cache"])) || %{}
      selected =
        cache_for_current
        |> Map.get(active_model, [])
        |> Enum.filter(&MapSet.member?(valid_ids, &1))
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

  defp validate_streams([]), do: :ok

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

      zone = orig[:zone_config] || orig["zone_config"]

      orig_cache =
        cond do
          is_map(orig[:model_classes_cache]) -> orig[:model_classes_cache]
          is_map(orig["model_classes_cache"]) -> orig["model_classes_cache"]
          is_binary(zone) && zone != "" ->
            case Jason.decode(zone) do
              {:ok, %{"model_classes_cache" => mc}} when is_map(mc) -> mc
              _ -> %{}
            end
          true -> %{}
        end

      orig_selected =
        cond do
          is_list(orig[:selected_classes]) -> orig[:selected_classes]
          is_list(orig["selected_classes"]) -> orig["selected_classes"]
          true -> nil
        end

      {selected_classes, model_classes_cache} =
        if to_string(new_model) != to_string(orig_model) do
          saved_cache =
            if to_string(orig_model) != "" and is_list(orig_selected) do
              Map.put(orig_cache, to_string(orig_model), orig_selected)
            else
              orig_cache
            end

          restored =
            Map.get(
              saved_cache,
              to_string(new_model),
              Web.ModelLoader.default_classes_for_model(new_model)
            )

          {restored, saved_cache}
        else
          cur_sel = orig_selected || Web.ModelLoader.default_classes_for_model(new_model)
          cur_cache =
            if to_string(new_model) != "", do: Map.put(orig_cache, to_string(new_model), cur_sel), else: orig_cache
          {cur_sel, cur_cache}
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
        model_classes_cache: model_classes_cache,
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

    model_classes_cache =
      case Jason.decode(s.zone_config || "{}") do
        {:ok, %{"model_classes_cache" => mc}} when is_map(mc) -> mc
        _ -> %{}
      end
      |> then(fn mc ->
        if model != "", do: Map.put_new(mc, model, selected_classes), else: mc
      end)

    %{
      stream_id: s.stream_id,
      rtsp_url: s.rtsp_url,
      title: s.title || "通道 #{s.position}: #{s.stream_id}",
      enabled: s.enabled,
      position: s.position,
      model: model,
      selected_classes: selected_classes,
      model_classes_cache: model_classes_cache,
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

  defp apply_active_tab_classes(socket, raw_tab_classes) do
    idx = socket.assigns.current_stream_idx
    streams = socket.assigns.config_streams
    active_model = to_string(socket.assigns.active_model || "")

    if is_nil(idx) or active_model == "" do
      socket
    else
      case Enum.at(streams, idx) do
        nil ->
          socket

        stream ->
          valid_ids = MapSet.new(Enum.map(socket.assigns.all_classes || [], & &1.id))

          tab_classes =
            raw_tab_classes
            |> Enum.filter(&MapSet.member?(valid_ids, &1))
            |> Enum.uniq()

          cache =
            (stream[:model_classes_cache] || %{})
            |> Map.put(active_model, tab_classes)

          enabled = parse_models(stream.model)

          # 只要当前模型至少选中 1 个类别就自动启用；全部取消勾选则自动停用
          new_enabled =
            if tab_classes != [] do
              if active_model in enabled, do: enabled, else: enabled ++ [active_model]
            else
              List.delete(enabled, active_model)
            end

          union_classes =
            new_enabled
            |> Enum.flat_map(fn mid ->
              valid = MapSet.new(Enum.map(Web.ModelLoader.classes_for_model(mid), & &1.id))
              cache |> Map.get(mid, []) |> Enum.filter(&MapSet.member?(valid, &1))
            end)
            |> Enum.uniq()

          updated_stream =
            stream
            |> Map.put(:model, join_models(new_enabled))
            |> Map.put(:model_classes_cache, cache)
            |> Map.put(:selected_classes, union_classes)

          updated_streams = List.replace_at(streams, idx, updated_stream)

          socket
          |> assign(:config_streams, updated_streams)
          |> assign(:selected_classes, tab_classes)
      end
    end
  end

  defp parse_models(nil), do: []

  defp parse_models(model_str) do
    model_str
    |> to_string()
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp join_models(list) when is_list(list) do
    list
    |> Enum.map(&to_string/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.join(",")
  end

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

  defp plc_action_matches?(%{"type" => "plc_write"} = action, op_id) do
    to_string(action["operation_id"] || action["plc_id"] || "") == to_string(op_id)
  end

  defp plc_action_matches?(_, _), do: false

  def bound_plc_operation_ids(rule) do
    rule
    |> Rules.decode_then_actions()
    |> Enum.filter(&(&1["type"] == "plc_write"))
    |> Enum.map(&to_string(&1["operation_id"] || &1["plc_id"] || ""))
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  def rules_for_stream(all_rules, stream_id) when is_list(all_rules) do
    Enum.filter(all_rules, &(&1.stream_id == to_string(stream_id || "")))
  end

  def rules_for_stream(_, _), do: []

  defp build_behavior_rows(stream_rules) do
    Enum.flat_map(stream_rules, fn rule ->
      rid = to_string(rule.id)

      rule
      |> bound_plc_operation_ids()
      |> Enum.map(fn op_id ->
        %{orig_rule_id: rid, orig_op_id: op_id, rule_id: rid, operation_id: op_id}
      end)
    end)
  end

  defp sync_behavior_rows_from_params(socket, bindings_map) do
    rows = socket.assigns[:behavior_rows] || []

    {updated_rows, changed_db?} =
      rows
      |> Enum.with_index()
      |> Enum.map_reduce(false, fn {row, idx}, changed ->
        case Map.get(bindings_map, to_string(idx)) do
          nil ->
            {row, changed}

          entry ->
            new_rid = to_string(Map.get(entry, "rule_id", row.rule_id) || "") |> String.trim()
            new_op = to_string(Map.get(entry, "operation_id", row.operation_id) || "") |> String.trim()

            if new_rid == row.rule_id and new_op == row.operation_id do
              {row, changed}
            else
              if is_binary(row.orig_rule_id) and row.orig_rule_id != "" and
                   is_binary(row.orig_op_id) and row.orig_op_id != "" and
                   (row.orig_rule_id != new_rid or row.orig_op_id != new_op) do
                remove_binding_from_db(row.orig_rule_id, row.orig_op_id)
              end

              if new_rid != "" and new_op != "" do
                add_binding_to_db(new_rid, new_op)
                {%{orig_rule_id: new_rid, orig_op_id: new_op, rule_id: new_rid, operation_id: new_op}, true}
              else
                {%{orig_rule_id: nil, orig_op_id: nil, rule_id: new_rid, operation_id: new_op},
                 changed or (row.orig_rule_id != nil)}
              end
            end
        end
      end)

    if changed_db? do
      socket
      |> assign(:all_rules, Rules.list_rules())
      |> assign(:behavior_rows, updated_rows)
    else
      assign(socket, :behavior_rows, updated_rows)
    end
  end

  defp add_binding_to_db(rule_id, op_id) do
    case Rules.get_rule(rule_id) do
      nil ->
        :ok

      rule ->
        actions = Rules.decode_then_actions(rule)

        unless Enum.any?(actions, &plc_action_matches?(&1, op_id)) do
          new_actions = actions ++ [%{"type" => "plc_write", "operation_id" => op_id}]

          case Rules.update_rule(rule, %{then_actions: new_actions}) do
            {:ok, updated} -> Web.Rules.Engine.reset_rule_state(updated.id)
            _ -> :ok
          end
        end
    end
  end

  defp apply_stream_panel_params(socket, params) do
    stream_param = to_string(params["stream"] || "") |> String.trim()

    if stream_param == "" do
      socket
    else
      case Enum.find_index(socket.assigns.config_streams, &(&1.stream_id == stream_param)) do
        nil ->
          socket

        idx ->
          active_panel =
            case params["panel"] do
              p when p in ["behavior", "plc", "rules"] -> :behavior
              _ -> :classes
            end

          stream = Enum.at(socket.assigns.config_streams, idx)
          enabled_models = parse_models(stream && stream.model)
          model = List.first(enabled_models) || ""
          cache = (stream && stream[:model_classes_cache]) || %{}
          classes = Web.ModelLoader.classes_for_model(model)
          valid_ids = MapSet.new(Enum.map(classes, & &1.id))

          selected =
            cond do
              is_list(Map.get(cache, model)) -> Map.get(cache, model)
              length(enabled_models) == 1 and is_list(stream && stream.selected_classes) -> stream.selected_classes
              true -> Web.ModelLoader.default_classes_for_model(model)
            end
            |> Enum.filter(&MapSet.member?(valid_ids, &1))

          matched = compute_matched_ids(classes, socket.assigns.class_search)
          plc_devices = PlcDevices.list_devices()
          all_rules = Rules.list_rules()
          stream_rules = if stream, do: rules_for_stream(all_rules, stream.stream_id), else: []
          behavior_rows = build_behavior_rows(stream_rules)
          default_rule_id = case stream_rules do [r | _] -> to_string(r.id); _ -> "" end
          default_op_id = case plc_devices do [d | _] -> d.operation_id; _ -> "" end

          socket
          |> assign(:current_stream_idx, idx)
          |> assign(:active_panel, active_panel)
          |> assign(:plc_devices, plc_devices)
          |> assign(:all_rules, all_rules)
          |> assign(:behavior_rows, behavior_rows)
          |> assign(:pending_bind_rule_id, default_rule_id)
          |> assign(:pending_bind_operation_id, default_op_id)
          |> assign(:active_model, model)
          |> assign(:all_classes, classes)
          |> assign(:selected_classes, selected)
          |> assign(:matched_class_ids, matched)
      end
    end
  end

  defp remove_binding_from_db(rule_id, op_id) do
    case Rules.get_rule(rule_id) do
      nil ->
        :ok

      rule ->
        new_actions =
          rule
          |> Rules.decode_then_actions()
          |> Enum.reject(&plc_action_matches?(&1, op_id))

        case Rules.update_rule(rule, %{then_actions: new_actions}) do
          {:ok, updated} -> Web.Rules.Engine.reset_rule_state(updated.id)
          _ -> :ok
        end
    end
  end
end
