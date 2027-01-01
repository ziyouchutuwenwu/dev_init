defmodule Web.Rules.Engine do
  @moduledoc """
  Runtime engine for evaluating visual linkage rules on incoming alerts,
  enforcing per-rule cooldowns, supporting cross-rule hit windows (`rule_hit`),
  and managing `on_timeout` ELSE reset timers.
  """
  use GenServer
  require Logger

  alias Web.Orm.Entity.Rule
  alias Web.Orm.Query.Rules
  alias Web.Rules.ActionExecutor
  alias Web.Rules.ConditionEvaluator
  alias Web.Rules.Identity

  def start_link(_opts) do
    GenServer.start_link(__MODULE__, %{}, name: __MODULE__)
  end

  @doc """
  Evaluates all enabled rules for `stream_id` against the incoming alert `params`.

  Two-phase evaluation guarantees deterministic ordering:
  1. Phase 1 evaluates base rules (rules without `rule_hit`), recording their
     latest hit timestamps inside the engine.
  2. Phase 2 evaluates composite rules (rules referencing other rules via `rule_hit`)
     against the set of rules hit in this frame OR still within their `cooldown_sec`
     validity window. Once a composite rule fires, the consumed child rule hits are
     cleared so duplicate frames do not double-fire the trigger.
  """
  def evaluate_alert(stream_id, params) when is_binary(stream_id) and is_map(params) do
    rules = Rules.list_enabled_rules_by_stream(stream_id)

    if rules == [] do
      {:ok, 0}
    else
      detections = if is_list(params["detections"]), do: params["detections"], else: []
      model = to_string(params["model_id"] || params["model"] || "")
      alert_type = to_string(params["alert_type"] || params["alert"] || "")

      {composite_rules, base_rules} = Enum.split_with(rules, &contains_rule_hit?/1)

      frame_ts = System.monotonic_time(:millisecond)

      # Phase 1: base rules evaluated sequentially with a unified frame timestamp
      # so same-frame matches share the exact same timestamp (deterministic `seq`).
      base_hit_pairs =
        base_rules
        |> Enum.map(fn rule ->
          evaluate_single_rule(rule, stream_id, model, alert_type, detections, MapSet.new(), %{}, frame_ts)
        end)
        |> Enum.reject(&is_nil/1)

      base_hit_ids =
        base_hit_pairs
        |> Enum.map(fn {id, _ts} -> to_string(id) end)
        |> MapSet.new()

      base_hit_timestamps =
        Map.new(base_hit_pairs, fn {id, ts} -> {to_string(id), ts} end)

      # Phase 2: composite rules referencing other rules via `rule_hit`
      if composite_rules != [] do
        rule_windows =
          Map.new(rules, fn r -> {to_string(r.id), max(0, r.cooldown_sec || 0) * 1000} end)

        active_hits =
          get_active_hits(stream_id, rule_windows)
          |> Map.merge(base_hit_timestamps)

        active_hit_ids =
          active_hits
          |> Map.keys()
          |> MapSet.new()
          |> MapSet.union(base_hit_ids)

        Enum.each(composite_rules, fn rule ->
          cond_map = Rules.decode_condition(rule)

          if seq_rule?(cond_map) do
            evaluate_seq_rule(
              rule,
              cond_map,
              stream_id,
              model,
              alert_type,
              detections,
              base_hit_ids,
              rule_windows,
              frame_ts
            )
          else
            matched =
              evaluate_single_rule(
                rule,
                stream_id,
                model,
                alert_type,
                detections,
                active_hit_ids,
                active_hits,
                frame_ts
              )

            if matched do
              referenced = referenced_rule_ids(rule)
              consume_hits(stream_id, referenced)
            end
          end
        end)
      end

      {:ok, length(rules)}
    end
  end

  def reset_rule_state(rule_id) do
    if Process.whereis(__MODULE__) do
      GenServer.cast(__MODULE__, {:reset_rule, rule_id})
    end
  end

  def check_and_mark_cooldown(rule_id, cooldown_sec, detections \\ []) do
    if Process.whereis(__MODULE__) do
      sigs = Identity.extract_signatures(detections)
      GenServer.call(__MODULE__, {:check_cooldown, rule_id, cooldown_sec, sigs})
    else
      true
    end
  end

  def record_hit(stream_id, rule_id, hit_ts \\ nil) do
    if Process.whereis(__MODULE__) do
      ts = if is_integer(hit_ts), do: hit_ts, else: System.monotonic_time(:millisecond)
      GenServer.call(__MODULE__, {:record_hit, stream_id, to_string(rule_id), ts})
    else
      :ok
    end
  end

  def get_active_hits(stream_id, rule_windows) do
    if Process.whereis(__MODULE__) do
      GenServer.call(__MODULE__, {:get_active_hits, stream_id, rule_windows})
    else
      %{}
    end
  end

  def get_active_hit_ids(stream_id, rule_windows) do
    get_active_hits(stream_id, rule_windows)
    |> Map.keys()
    |> MapSet.new()
  end

  def consume_hits(stream_id, rule_ids) when is_list(rule_ids) do
    if Process.whereis(__MODULE__) && rule_ids != [] do
      GenServer.call(__MODULE__, {:consume_hits, stream_id, Enum.map(rule_ids, &to_string/1)})
    end
  end

  def refresh_timeout_timer(%Rule{else_mode: "on_timeout", timeout_reset_sec: sec} = rule, context)
      when is_integer(sec) and sec > 0 do
    if Process.whereis(__MODULE__) do
      GenServer.cast(__MODULE__, {:refresh_timeout, rule.id, sec, Rules.decode_else_actions(rule), context})
    end
  end

  def refresh_timeout_timer(_, _), do: :ok

  defp seq_rule?(%{"op" => "seq", "items" => items}) when is_list(items) and items != [], do: true
  defp seq_rule?(_), do: false

  defp evaluate_seq_rule(
         %Rule{} = rule,
         %{"op" => "seq", "items" => items},
         stream_id,
         model,
         alert_type,
         detections,
         current_frame_hit_ids,
         rule_windows,
         frame_ts
       ) do
    matched? =
      if Process.whereis(__MODULE__) do
        GenServer.call(
          __MODULE__,
          {:advance_seq, stream_id, rule.id, items, current_frame_hit_ids, rule_windows, frame_ts}
        )
      else
        false
      end

    if matched? do
      record_hit(stream_id, rule.id, frame_ts)
      Rules.touch_last_triggered(rule.id)

      base_context = %{
        rule_id: rule.id,
        rule_name: rule.name,
        stream_id: stream_id,
        model: model,
        alert_type: alert_type,
        detections: detections,
        hit_rule_ids: current_frame_hit_ids,
        branch: "then"
      }

      then_actions = Rules.decode_then_actions(rule)
      ActionExecutor.execute_async(then_actions, base_context)

      if rule.else_mode == "on_timeout" do
        refresh_timeout_timer(rule, Map.put(base_context, :branch, "else_timeout"))
      end

      {rule.id, frame_ts}
    else
      nil
    end
  rescue
    e ->
      Logger.error("[rules:engine] 顺序规则 [#{rule.id}:#{rule.name}] 执行异常: #{Exception.message(e)}")
      nil
  end

  defp advance_seq_steps(step, deadline_ms, items, current_frame_hit_ids, rule_windows, frame_ts) do
    total = length(items)

    # Check timeout for the currently waiting step (step > 0)
    {step, deadline_ms} =
      if step > 0 and is_integer(deadline_ms) and frame_ts > deadline_ms do
        {0, nil}
      else
        {step, deadline_ms}
      end

    do_advance_seq(step, deadline_ms, total, items, current_frame_hit_ids, rule_windows, frame_ts)
  end

  defp do_advance_seq(step, _deadline_ms, total, _items, _hits, _windows, _ts) when step >= total do
    {:completed, 0, nil}
  end

  defp do_advance_seq(step, deadline_ms, total, items, current_frame_hit_ids, rule_windows, frame_ts) do
    item = Enum.at(items, step)

    if seq_item_matched?(item, current_frame_hit_ids) do
      next_step = step + 1

      if next_step >= total do
        {:completed, 0, nil}
      else
        hold_ms =
          case item do
            %{"type" => "rule_hit", "rule_id" => id} when id not in [nil, ""] ->
              Map.get(rule_windows, to_string(id), 0)

            _ ->
              0
          end

        next_deadline = frame_ts + hold_ms
        do_advance_seq(next_step, next_deadline, total, items, current_frame_hit_ids, rule_windows, frame_ts)
      end
    else
      {:waiting, step, deadline_ms}
    end
  end

  defp seq_item_matched?(%{"type" => "rule_hit", "rule_id" => id}, current_frame_hit_ids)
       when id not in [nil, ""] do
    MapSet.member?(current_frame_hit_ids, to_string(id))
  end

  defp seq_item_matched?(_, _), do: false

  defp evaluate_single_rule(
         %Rule{} = rule,
         stream_id,
         model,
         alert_type,
         detections,
         hit_rule_ids,
         hit_timestamps,
         frame_ts
       ) do
    condition = Rules.decode_condition(rule)

    base_context = %{
      rule_id: rule.id,
      rule_name: rule.name,
      stream_id: stream_id,
      model: model,
      alert_type: alert_type,
      detections: detections,
      hit_rule_ids: hit_rule_ids,
      hit_timestamps: hit_timestamps
    }

    matched? = ConditionEvaluator.evaluate(condition, detections, base_context)

    if matched? do
      hit_ts = if is_integer(frame_ts), do: frame_ts, else: System.monotonic_time(:millisecond)
      record_hit(stream_id, rule.id, hit_ts)

      if check_and_mark_cooldown(rule.id, rule.cooldown_sec || 0, detections) do
        Rules.touch_last_triggered(rule.id)
        then_actions = Rules.decode_then_actions(rule)
        ActionExecutor.execute_async(then_actions, Map.put(base_context, :branch, "then"))
      end

      if rule.else_mode == "on_timeout" do
        refresh_timeout_timer(rule, Map.put(base_context, :branch, "else_timeout"))
      end

      {rule.id, hit_ts}
    else
      if rule.else_mode == "on_event" do
        else_actions = Rules.decode_else_actions(rule)

        if else_actions != [] and check_and_mark_cooldown({rule.id, :else}, rule.cooldown_sec || 0, detections) do
          ActionExecutor.execute_async(else_actions, Map.put(base_context, :branch, "else"))
        end
      end

      nil
    end
  rescue
    e ->
      Logger.error("[rules:engine] 规则 [#{rule.id}:#{rule.name}] 执行异常: #{Exception.message(e)}")
      nil
  end

  defp contains_rule_hit?(%Rule{} = rule) do
    rule |> Rules.decode_condition() |> condition_has_rule_hit?()
  end

  defp condition_has_rule_hit?(%{"type" => "rule_hit"}), do: true

  defp condition_has_rule_hit?(%{"items" => items}) when is_list(items) do
    Enum.any?(items, &condition_has_rule_hit?/1)
  end

  defp condition_has_rule_hit?(%{"item" => item}) when is_map(item) do
    condition_has_rule_hit?(item)
  end

  defp condition_has_rule_hit?(_), do: false

  defp referenced_rule_ids(%Rule{} = rule) do
    rule |> Rules.decode_condition() |> collect_rule_ids() |> Enum.uniq()
  end

  defp collect_rule_ids(%{"type" => "rule_hit", "rule_id" => id}) when id not in [nil, ""] do
    [to_string(id)]
  end

  defp collect_rule_ids(%{"items" => items}) when is_list(items) do
    Enum.flat_map(items, &collect_rule_ids/1)
  end

  defp collect_rule_ids(%{"item" => item}) when is_map(item) do
    collect_rule_ids(item)
  end

  defp collect_rule_ids(_), do: []

  # ---- GenServer Callbacks ----

  @impl true
  def init(_) do
    {:ok, %{cooldowns: %{}, target_cooldowns: %{}, timers: %{}, hits: %{}, seq_states: %{}}}
  end

  @impl true
  def handle_call({:check_cooldown, key, cooldown_sec, sigs}, _from, state) do
    now_ms = System.monotonic_time(:millisecond)
    cooldown_ms = max(0, cooldown_sec || 0) * 1000

    cond do
      cooldown_ms == 0 ->
        {:reply, true, state}

      sigs == [] ->
        last_ms = Map.get(state.cooldowns, key)

        if is_nil(last_ms) or now_ms - last_ms >= cooldown_ms do
          {:reply, true, %{state | cooldowns: Map.put(state.cooldowns, key, now_ms)}}
        else
          {:reply, false, state}
        end

      true ->
        recent =
          state.target_cooldowns
          |> Map.get(key, [])
          |> Enum.filter(fn {_sig, ts} -> now_ms - ts < cooldown_ms end)

        all_seen? =
          Enum.all?(sigs, fn sig ->
            Enum.any?(recent, fn {prev_sig, _ts} -> Identity.same_target?(sig, prev_sig) end)
          end)

        if all_seen? do
          {:reply, false, %{state | target_cooldowns: Map.put(state.target_cooldowns, key, recent)}}
        else
          new_entries = Enum.map(sigs, fn sig -> {sig, now_ms} end) ++ recent
          new_entries = Enum.take(new_entries, 100)
          {:reply, true, %{state | target_cooldowns: Map.put(state.target_cooldowns, key, new_entries)}}
        end
    end
  end

  def handle_call({:record_hit, stream_id, rule_id, ts}, _from, state) do
    stream_hits = Map.get(state.hits, stream_id, %{})
    updated = Map.put(stream_hits, rule_id, ts)
    {:reply, :ok, %{state | hits: Map.put(state.hits, stream_id, updated)}}
  end

  def handle_call({:get_active_hits, stream_id, rule_windows}, _from, state) do
    now_ms = System.monotonic_time(:millisecond)
    stream_hits = Map.get(state.hits, stream_id, %{})

    active =
      stream_hits
      |> Enum.filter(fn {rule_id, hit_ms} ->
        window_ms = Map.get(rule_windows, rule_id, 0)
        window_ms > 0 and now_ms - hit_ms <= window_ms
      end)
      |> Map.new()

    {:reply, active, state}
  end

  def handle_call({:consume_hits, stream_id, rule_ids}, _from, state) do
    stream_hits =
      state.hits
      |> Map.get(stream_id, %{})
      |> Map.drop(rule_ids)

    {:reply, :ok, %{state | hits: Map.put(state.hits, stream_id, stream_hits)}}
  end

  def handle_call(
        {:advance_seq, stream_id, rule_id, items, current_frame_hit_ids, rule_windows, frame_ts},
        _from,
        state
      ) do
    key = {stream_id, to_string(rule_id)}
    %{step: step, deadline_ms: deadline_ms} = Map.get(state.seq_states, key, %{step: 0, deadline_ms: nil})

    case advance_seq_steps(step, deadline_ms, items, current_frame_hit_ids, rule_windows, frame_ts) do
      {:completed, _, _} ->
        {:reply, true, %{state | seq_states: Map.delete(state.seq_states, key)}}

      {:waiting, 0, _} ->
        {:reply, false, %{state | seq_states: Map.delete(state.seq_states, key)}}

      {:waiting, next_step, next_deadline} ->
        {:reply, false,
         %{state | seq_states: Map.put(state.seq_states, key, %{step: next_step, deadline_ms: next_deadline})}}
    end
  end

  @impl true
  def handle_cast({:refresh_timeout, rule_id, sec, else_actions, context}, state) do
    state = cancel_rule_timer(state, rule_id)

    if else_actions != [] do
      ref = Process.send_after(self(), {:timeout_reset, rule_id, else_actions, context}, sec * 1000)
      {:noreply, %{state | timers: Map.put(state.timers, rule_id, ref)}}
    else
      {:noreply, state}
    end
  end

  def handle_cast({:reset_rule, rule_id}, state) do
    state = cancel_rule_timer(state, rule_id)
    cooldowns = state.cooldowns |> Map.delete(rule_id) |> Map.delete({rule_id, :else})
    target_cooldowns = state.target_cooldowns |> Map.delete(rule_id) |> Map.delete({rule_id, :else})
    id_str = to_string(rule_id)
    hits = Map.new(state.hits, fn {sid, m} -> {sid, Map.delete(m, id_str)} end)
    seq_states = Map.reject(state.seq_states, fn {{_sid, rid}, _} -> rid == id_str end)
    {:noreply, %{state | cooldowns: cooldowns, target_cooldowns: target_cooldowns, hits: hits, seq_states: seq_states}}
  end

  @impl true
  def handle_info({:timeout_reset, rule_id, else_actions, context}, state) do
    Logger.info("[rules:engine] 规则 [#{rule_id}] 超时未命中，执行 ELSE 复位动作")
    ActionExecutor.execute_async(else_actions, context)
    {:noreply, %{state | timers: Map.delete(state.timers, rule_id)}}
  end

  defp cancel_rule_timer(state, rule_id) do
    case Map.pop(state.timers, rule_id) do
      {nil, _} ->
        state

      {ref, rest} ->
        Process.cancel_timer(ref)
        %{state | timers: rest}
    end
  end
end
