defmodule Web.Orm.Query.Rules do
  import Ecto.Query, warn: false
  alias Web.Repo
  alias Web.Orm.Entity.Rule

  def list_rules do
    Rule
    |> order_by([r], asc: r.stream_id, asc: r.priority, asc: r.id)
    |> Repo.all()
  end

  def list_rules_by_stream(stream_id) when is_binary(stream_id) do
    Rule
    |> where([r], r.stream_id == ^stream_id)
    |> order_by([r], asc: r.priority, asc: r.id)
    |> Repo.all()
  end

  def list_enabled_rules_by_stream(stream_id) when is_binary(stream_id) do
    Rule
    |> where([r], r.stream_id == ^stream_id and r.enabled == true)
    |> order_by([r], asc: r.priority, asc: r.id)
    |> Repo.all()
  end

  def get_rule(id) when is_integer(id), do: Repo.get(Rule, id)

  def get_rule(id) when is_binary(id) do
    case Integer.parse(id) do
      {n, ""} -> Repo.get(Rule, n)
      _ -> nil
    end
  end

  def get_rule(_), do: nil

  def create_rule(attrs) when is_map(attrs) do
    %Rule{}
    |> Rule.changeset(normalize_attrs(attrs))
    |> Repo.insert()
  end

  def update_rule(%Rule{} = rule, attrs) when is_map(attrs) do
    rule
    |> Rule.changeset(normalize_attrs(attrs))
    |> Repo.update()
  end

  def delete_rule(%Rule{} = rule) do
    Repo.delete(rule)
  end

  def move_rule(id, dir) when dir in [:up, :down, "up", "down"] do
    case get_rule(id) do
      nil ->
        {:error, :not_found}

      rule ->
        siblings = list_rules_by_stream(rule.stream_id)
        idx = Enum.find_index(siblings, &(&1.id == rule.id))
        step = if dir in [:up, "up"], do: -1, else: 1
        target_idx = if is_integer(idx), do: idx + step, else: -1

        if is_integer(idx) and target_idx >= 0 and target_idx < length(siblings) do
          a = Enum.at(siblings, idx)
          b = Enum.at(siblings, target_idx)

          reordered =
            siblings
            |> List.replace_at(idx, b)
            |> List.replace_at(target_idx, a)

          Repo.transaction(fn ->
            reordered
            |> Enum.with_index(1)
            |> Enum.each(fn {r, pos} ->
              new_priority = pos * 10
              from(x in Rule, where: x.id == ^r.id)
              |> Repo.update_all(set: [priority: new_priority])
            end)
          end)
        else
          {:ok, :unchanged}
        end
    end
  end

  def toggle_enabled(id, enabled) when is_boolean(enabled) do
    case get_rule(id) do
      nil -> {:error, :not_found}
      rule -> rule |> Rule.changeset(%{enabled: enabled}) |> Repo.update()
    end
  end

  def touch_last_triggered(id) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    from(r in Rule, where: r.id == ^id)
    |> Repo.update_all(set: [last_triggered_at: now])
  end

  def decode_condition(%Rule{condition: c}), do: decode_json_map(c)
  def decode_then_actions(%Rule{then_actions: a}), do: decode_json_list(a)
  def decode_else_actions(%Rule{else_actions: a}), do: decode_json_list(a)

  def decode_json_map(map) when is_map(map), do: map

  def decode_json_map(str) when is_binary(str) do
    case Jason.decode(str) do
      {:ok, map} when is_map(map) -> map
      _ -> %{}
    end
  end

  def decode_json_map(_), do: %{}

  def decode_json_list(list) when is_list(list), do: list

  def decode_json_list(str) when is_binary(str) do
    case Jason.decode(str) do
      {:ok, list} when is_list(list) -> list
      _ -> []
    end
  end

  def decode_json_list(_), do: []

  defp normalize_attrs(attrs) do
    condition = encode_field(Map.get(attrs, :condition, Map.get(attrs, "condition")), "{}")
    then_actions = encode_field(Map.get(attrs, :then_actions, Map.get(attrs, "then_actions")), "[]")
    else_actions = encode_field(Map.get(attrs, :else_actions, Map.get(attrs, "else_actions")), "[]")

    %{}
    |> maybe_put(:name, get_val(attrs, :name), &String.trim(to_string(&1)))
    |> maybe_put(:stream_id, get_val(attrs, :stream_id), &String.trim(to_string(&1)))
    |> maybe_put(:enabled, get_val(attrs, :enabled), &(&1 not in [false, "false", 0, "0", nil, ""]))
    |> maybe_put(:priority, get_val(attrs, :priority), &parse_int(&1, 100))
    |> maybe_put(:cooldown_sec, get_val(attrs, :cooldown_sec), &parse_int(&1, 1))
    |> maybe_put(:else_mode, get_val(attrs, :else_mode), &String.trim(to_string(&1)))
    |> maybe_put(:timeout_reset_sec, get_val(attrs, :timeout_reset_sec), &parse_int(&1, 0))
    |> maybe_put_encoded(:condition, Map.has_key?(attrs, :condition) or Map.has_key?(attrs, "condition"), condition)
    |> maybe_put_encoded(:then_actions, Map.has_key?(attrs, :then_actions) or Map.has_key?(attrs, "then_actions"), then_actions)
    |> maybe_put_encoded(:else_actions, Map.has_key?(attrs, :else_actions) or Map.has_key?(attrs, "else_actions"), else_actions)
  end

  defp get_val(map, key) do
    Map.get(map, key, Map.get(map, Atom.to_string(key)))
  end

  defp encode_field(val, _default) when is_map(val) or is_list(val), do: Jason.encode!(val)
  defp encode_field(val, _default) when is_binary(val) and val != "", do: val
  defp encode_field(_, default), do: default

  defp maybe_put(map, _key, nil, _fun), do: map
  defp maybe_put(map, key, val, fun), do: Map.put(map, key, fun.(val))

  defp maybe_put_encoded(map, key, true, val), do: Map.put(map, key, val)
  defp maybe_put_encoded(map, _key, false, _val), do: map

  defp parse_int(val, _default) when is_integer(val), do: val

  defp parse_int(val, default) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {n, _} -> n
      _ -> default
    end
  end

  defp parse_int(_, default), do: default
end
