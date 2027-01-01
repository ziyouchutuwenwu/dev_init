defmodule Web.Rules.ConditionEvaluator do
  @moduledoc """
  Recursive JSON condition tree evaluator for visual detection rules.

  Supported combinators:
  - `"all"` (AND): all items must evaluate to true
  - `"any"` (OR): at least one item must evaluate to true
  - `"seq"` (SEQ): all items must evaluate to true and match in order (by `hit_timestamps`)
  - `"not"` (NOT): negates `item` (or the `all` conjunction of `items`)

  Supported atomic condition types:
  - `"class_present"`: label present in detections (supports `min_count`, `max_count`, `min_conf`)
  - `"class_absent"`: label absent from detections (supports `min_conf`)
  - `"text_match"`: OCR / license plate text matches (`equals` | `contains` | `regex`)
  - `"rule_hit"`: matches server atomic rule result (`rule_id` / `rule_name` / `alert_type`)
  """

  @spec evaluate(map() | nil, list(), map()) :: boolean()
  def evaluate(condition, detections, context \\ %{})
  def evaluate(nil, _detections, _context), do: false
  def evaluate(condition, _detections, _context) when condition == %{}, do: false

  def evaluate(condition, detections, context) when is_map(condition) and is_list(detections) do
    cond do
      Map.has_key?(condition, "op") ->
        eval_combinator(condition, detections, context)

      Map.has_key?(condition, "type") ->
        eval_atom(condition, detections, context)

      true ->
        false
    end
  end

  defp eval_combinator(%{"op" => "all", "items" => items}, detections, context) when is_list(items) do
    case items do
      [] -> false
      list -> Enum.all?(list, &evaluate(&1, detections, context))
    end
  end

  defp eval_combinator(%{"op" => "any", "items" => items}, detections, context) when is_list(items) do
    Enum.any?(items, &evaluate(&1, detections, context))
  end

  defp eval_combinator(%{"op" => "seq", "items" => items}, detections, context) when is_list(items) do
    case items do
      [] ->
        false

      list ->
        if Enum.all?(list, &evaluate(&1, detections, context)) do
          hit_timestamps = context[:hit_timestamps] || context["hit_timestamps"] || %{}
          ordered_rule_timestamps =
            Enum.map(list, fn
              %{"type" => "rule_hit", "rule_id" => id} when id not in [nil, ""] ->
                Map.get(hit_timestamps, to_string(id))

              _ ->
                :skip
            end)
            |> Enum.reject(&(&1 == :skip))

          if length(ordered_rule_timestamps) <= 1 do
            true
          else
            Enum.all?(ordered_rule_timestamps, &is_integer/1) and
              ordered_rule_timestamps
              |> Enum.chunk_every(2, 1, :discard)
              |> Enum.all?(fn [t1, t2] -> t1 <= t2 end)
          end
        else
          false
        end
    end
  end

  defp eval_combinator(%{"op" => "not"} = node, detections, context) do
    cond do
      is_map(node["item"]) ->
        not evaluate(node["item"], detections, context)

      is_list(node["items"]) and node["items"] != [] ->
        not Enum.all?(node["items"], &evaluate(&1, detections, context))

      true ->
        false
    end
  end

  defp eval_combinator(_, _detections, _context), do: false

  defp eval_atom(%{"type" => "class_present"} = cond_map, detections, _context) do
    target_label = to_string(cond_map["label"] || "") |> String.trim()
    min_conf = parse_float(cond_map["min_conf"], 0.0)
    min_count = parse_int(cond_map["min_count"], 1)
    max_count = parse_optional_int(cond_map["max_count"])

    if target_label == "" do
      false
    else
      count =
        Enum.count(detections, fn d ->
          label_matches?(d, target_label) and detection_conf(d) >= min_conf
        end)

      count >= min_count and (is_nil(max_count) or count <= max_count)
    end
  end

  defp eval_atom(%{"type" => "class_absent"} = cond_map, detections, _context) do
    target_label = to_string(cond_map["label"] || "") |> String.trim()
    min_conf = parse_float(cond_map["min_conf"], 0.0)

    if target_label == "" do
      false
    else
      not Enum.any?(detections, fn d ->
        label_matches?(d, target_label) and detection_conf(d) >= min_conf
      end)
    end
  end

  defp eval_atom(%{"type" => "text_match"} = cond_map, detections, _context) do
    operator = to_string(cond_map["operator"] || "contains") |> String.downcase()
    expected = to_string(cond_map["value"] || "")
    target_label = to_string(cond_map["label"] || "") |> String.trim()
    min_conf = parse_float(cond_map["min_conf"], 0.0)

    if expected == "" do
      false
    else
      Enum.any?(detections, fn d ->
        label_ok? = target_label == "" or label_matches?(d, target_label)
        text = detection_text(d)
        label_ok? and detection_conf(d) >= min_conf and text != "" and text_matches?(text, operator, expected)
      end)
    end
  end

  defp eval_atom(%{"type" => "rule_hit"} = cond_map, detections, context) do
    raw_target = to_string(cond_map["rule_id"] || cond_map["value"] || "") |> String.trim()
    target = String.downcase(raw_target)

    if target == "" do
      false
    else
      hit_rule_ids = context[:hit_rule_ids] || context["hit_rule_ids"] || MapSet.new()
      ctx_alert_type = to_string(context["alert_type"] || context[:alert_type] || "") |> String.downcase()

      MapSet.member?(hit_rule_ids, raw_target) or
        ctx_alert_type == target or
        Enum.any?(detections, fn d ->
          rule_id = to_string(d["rule_id"] || get_in_map(d["extra"], "rule_id") || "") |> String.downcase()
          rule_name = to_string(d["rule_name"] || get_in_map(d["extra"], "rule_name") || "") |> String.downcase()
          alert_type = to_string(d["alert_type"] || "") |> String.downcase()

          rule_id == target or rule_name == target or alert_type == target or
            (alert_type != "" and String.contains?(alert_type, target))
        end)
    end
  end

  defp eval_atom(_, _detections, _context), do: false

  defp label_matches?(detection, target) when is_map(detection) do
    label = to_string(detection["label"] || detection["class"] || "") |> String.trim()
    norm_label = normalize_token(label)
    norm_target = normalize_token(target)

    norm_label == norm_target or alias_match?(norm_label, norm_target)
  end

  defp label_matches?(_, _), do: false

  defp normalize_token(str) do
    str
    |> String.downcase()
    |> String.replace("-", "_")
    |> String.replace(" ", "_")
  end

  defp alias_match?(a, b) do
    groups = [
      ~w(person 人员目标 人),
      ~w(forklift 工业搬运叉车 叉车),
      ~w(hardhat helmet 佩戴安全帽 安全帽),
      ~w(no_hardhat no_helmet 未戴安全帽),
      ~w(safety_vest vest 反光工作服 穿戴反光衣 反光衣),
      ~w(no_safety_vest no_vest 未穿反光衣),
      ~w(license_plate plate 机动车车牌 车牌),
      ~w(vehicle car 机动车辆 机动车 车辆)
    ]

    Enum.any?(groups, fn group -> a in group and b in group end)
  end

  defp detection_conf(d) when is_map(d) do
    parse_float(d["confidence"] || d["score"], 0.0)
  end

  defp detection_conf(_), do: 0.0

  defp detection_text(d) when is_map(d) do
    cond do
      is_binary(d["text"]) and d["text"] != "" -> d["text"]
      is_binary(d["plate_text"]) and d["plate_text"] != "" -> d["plate_text"]
      is_map(d["extra"]) and is_binary(d["extra"]["plate_text"]) -> d["extra"]["plate_text"]
      true -> ""
    end
  end

  defp detection_text(_), do: ""

  defp text_matches?(text, "equals", expected), do: String.trim(text) == String.trim(expected)
  defp text_matches?(text, "contains", expected), do: String.contains?(text, expected)

  defp text_matches?(text, "regex", pattern) do
    case Regex.compile(pattern) do
      {:ok, regex} -> Regex.match?(regex, text)
      {:error, _} -> false
    end
  end

  defp text_matches?(text, _, expected), do: String.contains?(text, expected)

  defp get_in_map(map, key) when is_map(map), do: Map.get(map, key)
  defp get_in_map(_, _), do: nil

  defp parse_float(val, _default) when is_float(val), do: val
  defp parse_float(val, _default) when is_integer(val), do: val * 1.0

  defp parse_float(val, default) when is_binary(val) do
    case Float.parse(String.trim(val)) do
      {f, _} -> f
      :error -> default
    end
  end

  defp parse_float(_, default), do: default

  defp parse_int(val, _default) when is_integer(val), do: val

  defp parse_int(val, default) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {n, _} -> n
      :error -> default
    end
  end

  defp parse_int(_, default), do: default

  defp parse_optional_int(nil), do: nil
  defp parse_optional_int(""), do: nil
  defp parse_optional_int(val) when is_integer(val), do: val

  defp parse_optional_int(val) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {n, _} -> n
      :error -> nil
    end
  end

  defp parse_optional_int(_), do: nil
end
