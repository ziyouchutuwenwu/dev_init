defmodule WebWeb.CalibrateLive do
  use WebWeb, :live_view

  alias Web.ModelLoader
  alias Web.Orm.Query.CalibrationRecords
  alias Web.Orm.Query.Streams

  @impl true
  def mount(_params, _session, socket) do
    gateway_url = ModelLoader.resolve_gateway_url()
    streams = safe_list_streams()

    first_stream_id =
      case streams do
        [first | _] -> to_string(first.stream_id || first.id)
        _ -> ""
      end

    socket =
      socket
      |> assign(:page_title, "标定")
      |> assign(:active_tab, :calibrate)
      |> assign(:ui_locked, Web.Orm.Query.Settings.ui_locked?())
      |> assign(:gateway_url, gateway_url)
      |> assign(:stream_list, streams)
      |> assign(:selected_stream_id, first_stream_id)
      |> assign(:label, "")
      |> assign(:threshold, "0.70")
      |> assign(:snapshot_b64, nil)
      |> assign(:snapshot_w, 0)
      |> assign(:snapshot_h, 0)
      |> assign(:snapshot_rois, [])
      |> assign(:selected_roi_idx, 0)
      |> assign(:manual_box, nil)
      |> assign(:roi_enabled, true)
      |> assign(:auto_deskew, true)
      |> assign(:bg_diff_thresh, "28")
      |> assign(:min_area, "400")
      |> assign(:global_threshold, "0.70")
      |> assign(:advanced_open, false)
      |> assign(:templates, [])
      |> assign(:thumbs, %{})
      |> assign(:preview_item, nil)
      |> assign(:error_msg, nil)
      |> load_templates()

    {:ok, socket}
  end

  @impl true
  def handle_event("refresh_templates", _params, socket) do
    {:noreply, socket |> assign(:error_msg, nil) |> load_templates()}
  end

  @impl true
  def handle_event("toggle_lock", _params, socket) do
    new_locked = !socket.assigns.ui_locked
    Web.Orm.Query.Settings.set_ui_locked(new_locked)
    {:noreply, assign(socket, :ui_locked, new_locked)}
  end

  @impl true
  def handle_event("update_add_form", params, socket) do
    new_stream_id = Map.get(params, "stream_id", socket.assigns.selected_stream_id)
    stream_changed = new_stream_id != socket.assigns.selected_stream_id

    socket =
      socket
      |> assign(:selected_stream_id, new_stream_id)
      |> assign(:label, Map.get(params, "label", socket.assigns.label))
      |> assign(:threshold, Map.get(params, "threshold", socket.assigns.threshold))

    socket =
      if stream_changed do
        socket
        |> assign(:snapshot_b64, nil)
        |> assign(:snapshot_rois, [])
        |> assign(:selected_roi_idx, 0)
        |> assign(:manual_box, nil)
      else
        socket
      end

    {:noreply, socket}
  end

  @impl true
  def handle_event("capture_snapshot", _params, socket) do
    {:noreply, do_capture_snapshot(socket)}
  end

  @impl true
  def handle_event("select_roi", %{"idx" => idx_str}, socket) do
    idx = parse_int(idx_str, 0)

    {:noreply,
     socket
     |> assign(:selected_roi_idx, idx)
     |> assign(:manual_box, nil)}
  end

  @impl true
  def handle_event("set_manual_box", %{"x1" => x1, "y1" => y1, "x2" => x2, "y2" => y2}, socket) do
    w = socket.assigns.snapshot_w
    h = socket.assigns.snapshot_h

    if w > 0 and h > 0 do
      rx1 = parse_float(x1, 0.0) |> max(0.0) |> min(1.0)
      ry1 = parse_float(y1, 0.0) |> max(0.0) |> min(1.0)
      rx2 = parse_float(x2, 0.0) |> max(0.0) |> min(1.0)
      ry2 = parse_float(y2, 0.0) |> max(0.0) |> min(1.0)

      if rx2 > rx1 and ry2 > ry1 do
        left = round(rx1 * w)
        top = round(ry1 * h)
        right = round(rx2 * w)
        bottom = round(ry2 * h)

        {:noreply,
         socket
         |> assign(:manual_box, %{rel: [rx1, ry1, rx2, ry2], box: [left, top, right, bottom]})
         |> assign(:selected_roi_idx, -1)}
      else
        {:noreply, socket}
      end
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("clear_manual_box", _params, socket) do
    {:noreply,
     socket
     |> assign(:manual_box, nil)
     |> assign(:selected_roi_idx, 0)}
  end

  @impl true
  def handle_event("open_preview", %{"index" => idx_str}, socket) do
    idx = parse_int(idx_str, -1)
    item = Enum.find(socket.assigns.templates, fn t -> t["index"] == idx end)
    thumb = Map.get(socket.assigns.thumbs, idx)
    record = CalibrationRecords.get_by_index(idx)

    preview =
      if item do
        %{
          item: item,
          thumb: thumb,
          record: record,
          box: if(record, do: CalibrationRecords.decode_json(record.box_json), else: nil),
          rel_box: if(record, do: CalibrationRecords.decode_json(record.rel_box_json), else: nil),
          polygon: if(record, do: CalibrationRecords.decode_json(record.polygon_json), else: nil)
        }
      else
        nil
      end

    {:noreply, assign(socket, :preview_item, preview)}
  end

  @impl true
  def handle_event("close_preview", _params, socket) do
    {:noreply, assign(socket, :preview_item, nil)}
  end

  @impl true
  def handle_event("add_template", params, socket) do
    gateway_url = socket.assigns.gateway_url
    label = params["label"] |> to_string() |> String.trim()
    stream_id = params["stream_id"] |> to_string() |> String.trim()
    threshold = parse_float(params["threshold"], 0.70)

    cond do
      gateway_url == "" ->
        {:noreply, put_flash(socket, :error, "请先在配置页设置网关地址")}

      stream_id == "" ->
        {:noreply, put_flash(socket, :error, "请选择摄像头")}

      label == "" ->
        {:noreply, put_flash(socket, :error, "请填写物体名称")}

      true ->
        selected_box =
          case socket.assigns.manual_box do
            %{box: [l, t, r, b]} when r > l and b > t ->
              [l, t, r, b]

            _ ->
              case Enum.at(socket.assigns.snapshot_rois, socket.assigns.selected_roi_idx) do
                %{"box" => [l, t, r, b]} when r > l and b > t -> [l, t, r, b]
                _ -> nil
              end
          end

        payload =
          %{
            "stream_id" => stream_id,
            "label" => label,
            "threshold" => threshold
          }
          |> then(fn p ->
            if selected_box, do: Map.put(p, "box_coords", selected_box), else: p
          end)

        url = String.trim_trailing(gateway_url, "/") <> "/api/calibrate/templates"

        case Req.post(url, json: payload, connect_options: [timeout: 2000], receive_timeout: 8000, retry: false) do
          {:ok, %Req.Response{status: status}} when status in 200..299 ->
            ModelLoader.load_available_models_with_status(gateway_url)
            socket = load_templates(socket)

            new_index =
              socket.assigns.templates
              |> Enum.map(& &1["index"])
              |> Enum.filter(&is_integer/1)
              |> Enum.max(fn -> nil end)

            if is_integer(new_index) do
              {rec_box, rec_rel, rec_poly} =
                case socket.assigns.manual_box do
                  %{box: b, rel: r} ->
                    {b, r, nil}

                  _ ->
                    case Enum.at(socket.assigns.snapshot_rois, socket.assigns.selected_roi_idx) do
                      %{} = roi -> {roi["box"], roi["rel_box"], roi["polygon"]}
                      _ -> {selected_box, nil, nil}
                    end
                end

              CalibrationRecords.upsert(%{
                template_index: new_index,
                stream_id: stream_id,
                label: label,
                threshold: threshold,
                box_json: if(rec_box, do: Jason.encode!(rec_box), else: nil),
                rel_box_json: if(rec_rel, do: Jason.encode!(rec_rel), else: nil),
                polygon_json: if(is_list(rec_poly) and length(rec_poly) >= 3, do: Jason.encode!(rec_poly), else: nil),
                image_width: socket.assigns.snapshot_w,
                image_height: socket.assigns.snapshot_h,
                image_b64: socket.assigns.snapshot_b64
              })
            end

            {:noreply,
             socket
             |> assign(:label, "")
             |> assign(:error_msg, nil)
             |> put_flash(:info, "已记住物体：#{label}")}

          {:ok, %Req.Response{body: body}} ->
            {:noreply, put_flash(socket, :error, "记住失败：#{extract_error(body)}")}

          {:error, reason} ->
            {:noreply, put_flash(socket, :error, "请求网关失败：#{Exception.message(reason)}")}
        end
    end
  end

  @impl true
  def handle_event("delete_template", %{"index" => index}, socket) do
    gateway_url = socket.assigns.gateway_url
    url = String.trim_trailing(gateway_url, "/") <> "/api/calibrate/templates/#{index}"

    case Req.delete(url, connect_options: [timeout: 2000], receive_timeout: 5000, retry: false) do
      {:ok, %Req.Response{status: status}} when status in 200..299 ->
        CalibrationRecords.delete_by_index(parse_int(index, -1))
        ModelLoader.load_available_models_with_status(gateway_url)
        {:noreply, socket |> put_flash(:info, "已删除这张照片") |> load_templates()}

      {:ok, %Req.Response{body: body}} ->
        {:noreply, put_flash(socket, :error, "删除失败：#{extract_error(body)}")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "请求网关失败：#{Exception.message(reason)}")}
    end
  end

  @impl true
  def handle_event("clear_templates", _params, socket) do
    gateway_url = socket.assigns.gateway_url
    url = String.trim_trailing(gateway_url, "/") <> "/api/calibrate/templates"

    case Req.delete(url, connect_options: [timeout: 2000], receive_timeout: 5000, retry: false) do
      {:ok, %Req.Response{status: status}} when status in 200..299 ->
        CalibrationRecords.clear_all()
        ModelLoader.load_available_models_with_status(gateway_url)
        {:noreply, socket |> put_flash(:info, "已清空全部已记住的物体") |> load_templates()}

      {:ok, %Req.Response{body: body}} ->
        {:noreply, put_flash(socket, :error, "清空失败：#{extract_error(body)}")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "请求网关失败：#{Exception.message(reason)}")}
    end
  end

  @impl true
  def handle_event("reload_templates", _params, socket) do
    gateway_url = socket.assigns.gateway_url
    url = String.trim_trailing(gateway_url, "/") <> "/api/calibrate/reload"

    case Req.post(url, json: %{}, connect_options: [timeout: 2000], receive_timeout: 5000, retry: false) do
      {:ok, %Req.Response{status: status}} when status in 200..299 ->
        ModelLoader.load_available_models_with_status(gateway_url)
        {:noreply, socket |> put_flash(:info, "已重新读取") |> load_templates()}

      {:ok, %Req.Response{body: body}} ->
        {:noreply, put_flash(socket, :error, "读取失败：#{extract_error(body)}")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "请求网关失败：#{Exception.message(reason)}")}
    end
  end

  @impl true
  def handle_event("toggle_advanced", _params, socket) do
    {:noreply, assign(socket, :advanced_open, !socket.assigns.advanced_open)}
  end

  @impl true
  def handle_event("update_config_form", params, socket) do
    socket =
      socket
      |> assign(:roi_enabled, params["roi_enabled"] == "true" || params["roi_enabled"] == "on")
      |> assign(:auto_deskew, params["auto_deskew"] == "true" || params["auto_deskew"] == "on")
      |> assign(:bg_diff_thresh, Map.get(params, "bg_diff_thresh", socket.assigns.bg_diff_thresh))
      |> assign(:min_area, Map.get(params, "min_area", socket.assigns.min_area))
      |> assign(:global_threshold, Map.get(params, "global_threshold", socket.assigns.global_threshold))

    {:noreply, socket}
  end

  @impl true
  def handle_event("save_config", params, socket) do
    gateway_url = socket.assigns.gateway_url

    payload = %{
      "roi_enabled" => params["roi_enabled"] == "true" || params["roi_enabled"] == "on",
      "auto_deskew" => params["auto_deskew"] == "true" || params["auto_deskew"] == "on",
      "bg_diff_thresh" => parse_int(params["bg_diff_thresh"], 28),
      "min_area" => parse_int(params["min_area"], 400),
      "sim_threshold" => parse_float(params["global_threshold"], 0.70)
    }

    url = String.trim_trailing(gateway_url, "/") <> "/api/calibrate/config"

    case Req.post(url, json: payload, connect_options: [timeout: 2000], receive_timeout: 5000, retry: false) do
      {:ok, %Req.Response{status: status}} when status in 200..299 ->
        {:noreply,
         socket
         |> assign(:roi_enabled, payload["roi_enabled"])
         |> assign(:auto_deskew, payload["auto_deskew"])
         |> assign(:bg_diff_thresh, to_string(payload["bg_diff_thresh"]))
         |> assign(:min_area, to_string(payload["min_area"]))
         |> assign(:global_threshold, :erlang.float_to_binary(payload["sim_threshold"], decimals: 2))
         |> put_flash(:info, "画面环境设置已保存并生效，预览图已刷新")
         |> do_capture_snapshot()}

      {:ok, %Req.Response{body: body}} ->
        {:noreply, put_flash(socket, :error, "保存失败：#{extract_error(body)}")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "请求网关失败：#{Exception.message(reason)}")}
    end
  end

  defp do_capture_snapshot(socket) do
    gateway_url = socket.assigns.gateway_url
    stream_id = socket.assigns.selected_stream_id

    if gateway_url == "" or stream_id == "" do
      put_flash(socket, :error, "请先选择摄像头")
    else
      url = String.trim_trailing(gateway_url, "/") <> "/api/calibrate/snapshot/#{stream_id}"

      case Req.get(url, connect_options: [timeout: 2000], receive_timeout: 8000, retry: false) do
        {:ok, %Req.Response{status: 200, body: %{"image_b64" => b64} = body}} when is_binary(b64) ->
          rois = Map.get(body, "rois", [])

          socket
          |> assign(:snapshot_b64, b64)
          |> assign(:snapshot_w, Map.get(body, "width", 0))
          |> assign(:snapshot_h, Map.get(body, "height", 0))
          |> assign(:snapshot_rois, if(is_list(rois), do: rois, else: []))
          |> assign(:selected_roi_idx, 0)
          |> assign(:manual_box, nil)
          |> assign(:error_msg, nil)

        {:ok, %Req.Response{body: body}} ->
          put_flash(socket, :error, "抓拍失败：#{extract_error(body)}")

        {:error, reason} ->
          put_flash(socket, :error, "抓拍请求失败：#{Exception.message(reason)}")
      end
    end
  end

  defp load_templates(socket) do
    gateway_url = socket.assigns.gateway_url

    if gateway_url == "" do
      socket |> assign(:templates, []) |> assign(:thumbs, %{}) |> assign(:error_msg, "未配置网关地址，请先在配置页设置")
    else
      url = String.trim_trailing(gateway_url, "/") <> "/api/calibrate/templates"

      case Req.get(url, connect_options: [timeout: 1500], receive_timeout: 3000, retry: false) do
        {:ok, %Req.Response{status: 200, body: %{"templates" => list}}} when is_list(list) ->
          thumbs = fetch_thumbs(gateway_url, list)
          socket |> assign(:templates, list) |> assign(:thumbs, thumbs) |> assign(:error_msg, nil)

        {:ok, %Req.Response{status: status, body: body}} ->
          socket
          |> assign(:templates, [])
          |> assign(:thumbs, %{})
          |> assign(:error_msg, "读取失败 (HTTP #{status}): #{extract_error(body)}")

        {:error, reason} ->
          socket
          |> assign(:templates, [])
          |> assign(:thumbs, %{})
          |> assign(:error_msg, "连接网关失败: #{Exception.message(reason)}")
      end
    end
  end

  defp fetch_thumbs(gateway_url, templates) do
    base = String.trim_trailing(gateway_url, "/")

    Enum.reduce(templates, %{}, fn item, acc ->
      idx = item["index"]

      if is_integer(idx) do
        case Req.get("#{base}/api/calibrate/templates/#{idx}/thumb",
               connect_options: [timeout: 1000],
               receive_timeout: 2000,
               retry: false
             ) do
          {:ok, %Req.Response{status: 200, body: %{"image_b64" => b64}}} when is_binary(b64) and b64 != "" ->
            Map.put(acc, idx, b64)

          _ ->
            acc
        end
      else
        acc
      end
    end)
  end

  defp safe_list_streams do
    try do
      Streams.list_streams()
    rescue
      _ -> []
    end
  end

  defp parse_int(val, default) do
    s = val |> to_string() |> String.trim()

    case Integer.parse(s) do
      {n, ""} -> n
      _ -> default
    end
  end

  defp parse_float(val, default) do
    s = val |> to_string() |> String.trim()

    case Float.parse(s) do
      {f, _} -> f
      :error -> default
    end
  end

  defp extract_error(%{"message" => msg}), do: to_string(msg)
  defp extract_error(other), do: inspect(other)
end
