defmodule Web.Rules.Identity do
  @moduledoc """
  Auxiliary same-target identity verification combining:
  1. Hard identifier: OCR / license plate `text`
  2. Tracker identifier: `track_id`
  3. Spatial fallback: normalized `rel_box` IoU / `center` distance + area ratio
     (catches track_id switches caused by brief occlusion or box jitter)
  """

  @iou_same_threshold 0.45
  @center_dist_same_threshold 0.08
  @min_area_ratio 0.5

  @spec extract_signatures(list()) :: list(map())
  def extract_signatures(detections) when is_list(detections) do
    detections
    |> Enum.filter(&is_map/1)
    |> Enum.map(&to_signature/1)
    |> Enum.filter(&has_identity?/1)
  end

  def extract_signatures(_), do: []

  @spec to_signature(map()) :: map()
  def to_signature(det) when is_map(det) do
    text =
      cond do
        is_binary(det["text"]) and String.trim(det["text"]) != "" -> String.trim(det["text"])
        is_binary(det["plate_text"]) and String.trim(det["plate_text"]) != "" -> String.trim(det["plate_text"])
        is_map(det["extra"]) and is_binary(det["extra"]["plate_text"]) -> String.trim(det["extra"]["plate_text"])
        true -> nil
      end

    rel_box = parse_box(det["rel_box"])
    center = parse_center(det["center"], rel_box)

    %{
      label: to_string(det["label"] || det["class"] || "") |> String.downcase() |> String.trim(),
      track_id: det["track_id"],
      text: text,
      rel_box: rel_box,
      center: center
    }
  end

  def has_identity?(%{track_id: tid, text: text, rel_box: box, center: center}) do
    not is_nil(tid) or (is_binary(text) and text != "") or not is_nil(box) or not is_nil(center)
  end

  @spec same_target?(map(), map()) :: boolean()
  def same_target?(a, b) when is_map(a) and is_map(b) do
    label_compatible? = a.label == "" or b.label == "" or a.label == b.label

    cond do
      not label_compatible? ->
        false

      is_binary(a.text) and a.text != "" and is_binary(b.text) and b.text != "" ->
        a.text == b.text

      not is_nil(a.track_id) and not is_nil(b.track_id) and a.track_id == b.track_id ->
        true

      spatial_match?(a, b) ->
        true

      true ->
        false
    end
  end

  def same_target?(_, _), do: false

  def spatial_match?(a, b) do
    cond do
      not is_nil(a.rel_box) and not is_nil(b.rel_box) ->
        iou = calc_iou(a.rel_box, b.rel_box)
        dist = calc_dist(a.center, b.center)
        ratio = area_ratio(a.rel_box, b.rel_box)

        iou >= @iou_same_threshold or (dist <= @center_dist_same_threshold and ratio >= @min_area_ratio)

      not is_nil(a.center) and not is_nil(b.center) ->
        calc_dist(a.center, b.center) <= @center_dist_same_threshold

      true ->
        false
    end
  end

  def calc_iou([ax1, ay1, ax2, ay2], [bx1, by1, bx2, by2]) do
    x_left = max(min(ax1, ax2), min(bx1, bx2))
    y_top = max(min(ay1, ay2), min(by1, by2))
    x_right = min(max(ax1, ax2), max(bx1, bx2))
    y_bottom = min(max(ay1, ay2), max(by1, by2))

    if x_right <= x_left or y_bottom <= y_top do
      0.0
    else
      inter = (x_right - x_left) * (y_bottom - y_top)
      area_a = abs(ax2 - ax1) * abs(ay2 - ay1)
      area_b = abs(bx2 - bx1) * abs(by2 - by1)
      union = area_a + area_b - inter
      if union > 0.0, do: inter / union, else: 0.0
    end
  end

  def calc_iou(_, _), do: 0.0

  def calc_dist([x1, y1], [x2, y2]) do
    dx = x1 - x2
    dy = y1 - y2
    :math.sqrt(dx * dx + dy * dy)
  end

  def calc_dist(_, _), do: 1.0

  def area_ratio([ax1, ay1, ax2, ay2], [bx1, by1, bx2, by2]) do
    area_a = abs(ax2 - ax1) * abs(ay2 - ay1)
    area_b = abs(bx2 - bx1) * abs(by2 - by1)
    max_a = max(area_a, area_b)
    if max_a > 0.0, do: min(area_a, area_b) / max_a, else: 0.0
  end

  def area_ratio(_, _), do: 0.0

  defp parse_box([x1, y1, x2, y2])
       when is_number(x1) and is_number(y1) and is_number(x2) and is_number(y2) do
    [x1 * 1.0, y1 * 1.0, x2 * 1.0, y2 * 1.0]
  end

  defp parse_box(_), do: nil

  defp parse_center([cx, cy], _box) when is_number(cx) and is_number(cy) do
    [cx * 1.0, cy * 1.0]
  end

  defp parse_center(_, [x1, y1, x2, y2]) do
    [(x1 + x2) / 2.0, (y1 + y2) / 2.0]
  end

  defp parse_center(_, _), do: nil
end
