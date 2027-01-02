defmodule Web.Rules.Engine do
  @moduledoc """
  Runtime engine for evaluating single-frame visual linkage rules on incoming alerts,
  enforcing per-rule / per-target cooldowns, and managing `on_timeout` / `on_event`
  ELSE reset actions.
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
  Evaluates all enabled single-frame rules for `stream_id` against the incoming alert `params`.
  """
  def evaluate_alert(stream_id, params) when is_binary(stream_id) and is_map(params) do
    rules = Rules.list_enabled_rules_by_stream(stream_id)

    if rules == [] do
      {:ok, 0}
    else
      detections = if is_list(params["detections"]), do: params["detections"], else: []
      model = to_string(params["model_id"] || params["model"] || "")
      alert_type = to_string(params["alert_type"] || params["alert"] || "")

      Enum.each(rules, fn rule ->
        evaluate_single_rule(rule, stream_id, model, alert_type, detections)
      end)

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

  def refresh_timeout_timer(%Rule{else_mode: "on_timeout", timeout_reset_sec: sec} = rule, context)
      when is_integer(sec) and sec > 0 do
    if Process.whereis(__MODULE__) do
      GenServer.cast(__MODULE__, {:refresh_timeout, rule.id, sec, Rules.decode_else_actions(rule), context})
    end
  end

  def refresh_timeout_timer(_, _), do: :ok

  defp evaluate_single_rule(%Rule{} = rule, stream_id, model, alert_type, detections) do
    condition = Rules.decode_condition(rule)

    base_context = %{
      rule_id: rule.id,
      rule_name: rule.name,
      stream_id: stream_id,
      model: model,
      alert_type: alert_type,
      detections: detections
    }

    if ConditionEvaluator.evaluate(condition, detections, base_context) do
      if check_and_mark_cooldown(rule.id, rule.cooldown_sec || 0, detections) do
        Rules.touch_last_triggered(rule.id)
        then_actions = Rules.decode_then_actions(rule)
        ActionExecutor.execute_async(then_actions, Map.put(base_context, :branch, "then"))
      end

      if rule.else_mode == "on_timeout" do
        refresh_timeout_timer(rule, Map.put(base_context, :branch, "else_timeout"))
      end

      rule.id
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

  # ---- GenServer Callbacks ----

  @impl true
  def init(_) do
    {:ok, %{cooldowns: %{}, target_cooldowns: %{}, timers: %{}}}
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
    {:noreply, %{state | cooldowns: cooldowns, target_cooldowns: target_cooldowns}}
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
