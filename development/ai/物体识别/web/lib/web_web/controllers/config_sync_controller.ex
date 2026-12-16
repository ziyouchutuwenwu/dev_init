defmodule WebWeb.ConfigSyncController do
  use WebWeb, :controller

  alias Web.Orm.Query.Settings
  alias Web.Orm.Query.Streams
  alias Web.DataSync


  def save_local(conn, params) do
    if url = params["gateway_url"] do
      Settings.set_gateway_url(url)
    end

    if Map.has_key?(params, "alert_callback_url") do
      Settings.set_alert_callback_url(params["alert_callback_url"])
    end

    if Map.has_key?(params, "alert_cooldown_sec") do
      Settings.set_alert_cooldown_sec(params["alert_cooldown_sec"])
    end

    if Map.has_key?(params, "alert_timeout_sec") do
      Settings.set_alert_timeout_sec(params["alert_timeout_sec"])
    end

    gateway_url = Settings.get_gateway_url()
    alert_callback_url = Settings.get_alert_callback_url()
    alert_cooldown_sec = Settings.get_alert_cooldown_sec()
    alert_timeout_sec = Settings.get_alert_timeout_sec()

    case save_streams_if_present(params["streams"]) do
      {:ok, streams} ->
        json(conn, %{
          success: true,
          message: "保存成功",
          gateway_url: gateway_url,
          alert_callback_url: alert_callback_url,
          alert_cooldown_sec: alert_cooldown_sec,
          alert_timeout_sec: alert_timeout_sec,
          streams: serialize_streams(streams)
        })

      {:error, reason} ->
        conn
        |> put_status(:bad_request)
        |> json(%{success: false, message: "保存失败: #{inspect(reason)}"})
    end
  end

  def sync_to_hardware(conn, params) do
    if url = params["gateway_url"] do
      Settings.set_gateway_url(url)
    end

    if Map.has_key?(params, "alert_callback_url") do
      Settings.set_alert_callback_url(params["alert_callback_url"])
    end

    if Map.has_key?(params, "alert_cooldown_sec") do
      Settings.set_alert_cooldown_sec(params["alert_cooldown_sec"])
    end

    if Map.has_key?(params, "alert_timeout_sec") do
      Settings.set_alert_timeout_sec(params["alert_timeout_sec"])
    end

    gateway_url = Settings.get_gateway_url()
    alert_callback_url = Settings.get_alert_callback_url()
    alert_cooldown_sec = Settings.get_alert_cooldown_sec()
    alert_timeout_sec = Settings.get_alert_timeout_sec()

    case save_streams_if_present(params["streams"]) do
      {:ok, streams} ->
        case DataSync.sync_to_gateway(
               gateway_url,
               streams,
               alert_callback_url,
               alert_cooldown_sec,
               alert_timeout_sec
             ) do
          {:ok, _res} ->
            json(conn, %{
              success: true,
              hardware_synced: true,
              message: "保存成功",
              gateway_url: gateway_url,
              alert_callback_url: alert_callback_url,
              alert_cooldown_sec: alert_cooldown_sec,
              alert_timeout_sec: alert_timeout_sec,
              streams: serialize_streams(streams)
            })

          {:error, reason} ->
            json(conn, %{
              success: false,
              hardware_synced: false,
              message: "保存失败: #{reason}",
              gateway_url: gateway_url,
              alert_callback_url: alert_callback_url,
              alert_cooldown_sec: alert_cooldown_sec,
              alert_timeout_sec: alert_timeout_sec,
              streams: serialize_streams(streams)
            })
        end

      {:error, reason} ->
        conn
        |> put_status(:bad_request)
        |> json(%{
          success: false,
          hardware_synced: false,
          message: "保存失败: #{inspect(reason)}",
          gateway_url: gateway_url,
          streams: serialize_streams(Streams.list_streams())
        })
    end
  end

  def get_zone(conn, %{"stream_id" => stream_id}) do
    case Streams.get_stream_by_stream_id(stream_id) do
      nil ->
        conn
        |> put_status(:not_found)
        |> json(%{error: "stream not found"})

      stream ->
        cfg =
          case stream.zone_config do
            nil ->
              nil

            str when is_binary(str) ->
              case Jason.decode(str) do
                {:ok, val} -> val
                _ -> str
              end
          end

        json(conn, %{stream_id: stream_id, config: cfg})
    end
  end

  def save_zone(conn, %{"stream_id" => stream_id} = params) do
    raw_cfg = params["config"] || params["zone_config"] || Map.drop(params, ["stream_id"])
    stream = Streams.get_stream_by_stream_id(stream_id)
    target_enabled = if stream, do: stream.enabled, else: true
    target_model = if stream && stream.model && String.trim(to_string(stream.model)) != "", do: stream.model, else: Web.ModelLoader.first_model_id()

    zone_res =
      case raw_cfg do
        str when is_binary(str) ->
          case Jason.decode(str) do
            {:ok, map} when is_map(map) ->
              synced =
                map
                |> Map.put("enabled", target_enabled)
                |> Map.put("model", target_model)

              synced =
                if Map.has_key?(synced, "rules") and is_list(synced["rules"]) and length(synced["rules"]) > 0 do
                  synced
                else
                  Map.put(synced, "rules", [])
                end
              {:ok, Jason.encode!(synced)}

            {:ok, _} ->
              {:ok, str}

            {:error, err} ->
              {:error, "非法 JSON 格式: #{inspect(err)}"}
          end

        map when is_map(map) ->
          synced =
            map
            |> Map.put("enabled", target_enabled)
            |> Map.put("model", target_model)

          synced =
            if Map.has_key?(synced, "rules") and is_list(synced["rules"]) and length(synced["rules"]) > 0 do
              synced
            else
              Map.put(synced, "rules", [])
            end
          case Jason.encode(synced) do
            {:ok, encoded} ->
              {:ok, encoded}

            {:error, err} ->
              {:error, "JSON 序列化失败: #{inspect(err)}"}
          end

        _ ->
          {:ok,
           Jason.encode!(%{
             "enabled" => target_enabled,
             "model" => target_model,
             "trigger_box" => [0.05, 0.05, 0.95, 0.95],
             "roi" => %{"type" => "rect", "coords" => [0.05, 0.05, 0.95, 0.95]},
             "target_classes" => Web.ModelLoader.default_classes_for_model(target_model),
             "rules" => []
           })}
      end

    case zone_res do
      {:error, msg} ->
        conn
        |> put_status(:bad_request)
        |> json(%{success: false, error: msg})

      {:ok, zone_str} ->
        case Streams.update_zone_config(stream_id, zone_str) do
          {:ok, stream} ->
            gateway_url = Settings.get_gateway_url()

            gateway_synced =
              if is_binary(gateway_url) && String.trim(gateway_url) != "" do
                gateway_payload =
                  case Jason.decode(zone_str) do
                    {:ok, m} when is_map(m) ->
                      m
                      |> Map.put("enabled", target_enabled)
                      |> Map.put("model", target_model)
                      |> Jason.encode!()
                    _ -> zone_str
                  end

                DataSync.sync_zone_to_gateway(gateway_url, stream_id, gateway_payload) == :ok
              else
                false
              end

            json(conn, %{
              success: true,
              stream_id: stream.stream_id,
              zone_config: stream.zone_config,
              gateway_synced: gateway_synced
            })

          {:error, reason} ->
            conn
            |> put_status(:bad_request)
            |> json(%{success: false, error: inspect(reason)})
        end
    end
  end

  def toggle_stream(conn, %{"stream_id" => stream_id}) do
    case Streams.get_stream_by_stream_id(stream_id) do
      nil ->
        conn
        |> put_status(:not_found)
        |> json(%{success: false, error: "流不存在"})

      stream ->
        new_enabled = !stream.enabled
        case Streams.update_stream_enabled(stream_id, new_enabled) do
          {:ok, updated} ->
            gateway_url = Settings.get_gateway_url()
            if is_binary(gateway_url) and String.trim(gateway_url) != "" do
              Task.start(fn ->
                DataSync.sync_to_gateway(
                  gateway_url,
                  Streams.list_streams(),
                  Settings.get_alert_callback_url() || "",
                  Settings.get_alert_cooldown_sec() || "1",
                  Settings.get_alert_timeout_sec() || "3"
                )
              end)
            end
            json(conn, %{success: true, stream_id: stream_id, enabled: updated.enabled})

          {:error, err} ->
            conn
            |> put_status(:bad_request)
            |> json(%{success: false, error: inspect(err)})
        end
    end
  end

  defp save_streams_if_present(nil), do: {:ok, Streams.list_streams()}

  defp save_streams_if_present(streams) when is_list(streams) do
    with {:ok, saved} <- Streams.replace_all_streams(streams) do
      Web.Plc.sync_channels(saved)
      {:ok, saved}
    end
  end

  defp save_streams_if_present(_), do: {:ok, Streams.list_streams()}

  def serialize_streams(streams) do
    Enum.map(streams, fn s ->
      %{
        id: s.stream_id,
        stream_id: s.stream_id,
        title: s.title,
        url: s.rtsp_url,
        rtsp_url: s.rtsp_url,
        enabled: s.enabled,
        position: s.position,
        model: s.model || Web.ModelLoader.first_model_id(),
        zone_config: s.zone_config
      }
    end)
  end
end
