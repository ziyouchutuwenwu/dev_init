defmodule Web.Rules.ActionExecutor do
  @moduledoc """
  Executes a sequence of rule actions asynchronously in order without blocking
  the HTTP alert controller or PLC Worker processes.

  Supported actions:
  - `plc_write`: writes a dynamic value/address to a PLC device in the pool (`plc_id`)
  - `delay`: sleeps `ms` milliseconds inside the executor task (capped at 60s)
  - `alert`: broadcasts an alert notification via `Web.PubSub` (`"alerts"`)
  - `webhook`: sends an HTTP POST JSON payload to `url`
  """
  require Logger

  @max_delay_ms 60_000

  def execute_async(actions, context \\ %{}) when is_list(actions) do
    if actions == [] do
      :ok
    else
      Task.start(fn -> execute_sync(actions, context) end)
      :ok
    end
  end

  def execute_sync(actions, context \\ %{}) when is_list(actions) do
    Enum.each(actions, fn action ->
      try do
        run_action(action, context)
      rescue
        e ->
          Logger.error("[rules:action] 动作执行异常: #{inspect(action)} => #{Exception.message(e)}")
      end
    end)

    :ok
  end

  defp run_action(%{"type" => "plc_write"} = action, _context) do
    operation_id = to_string(action["operation_id"] || action["plc_id"] || "") |> String.trim()

    if operation_id == "" do
      Logger.warning("[rules:action] plc_write 缺少 operation_id，跳过: #{inspect(action)}")
    else
      params =
        action
        |> Map.drop(["type", "operation_id", "plc_id"])
        |> then(fn p ->
          if Map.has_key?(p, "value") and not Map.has_key?(p, "write_value") do
            Map.put(p, "write_value", p["value"])
          else
            p
          end
        end)

      Web.Plc.write_async(operation_id, params)
    end
  end

  defp run_action(%{"type" => "delay"} = action, _context) do
    ms =
      case action["ms"] do
        n when is_integer(n) -> n
        s when is_binary(s) -> case Integer.parse(String.trim(s)) do {n, _} -> n; _ -> 0 end
        _ -> 0
      end
      |> max(0)
      |> min(@max_delay_ms)

    if ms > 0 do
      Process.sleep(ms)
    end
  end

  defp run_action(%{"type" => "alert"} = action, context) do
    level = to_string(action["level"] || "warning")
    stream_id = to_string(context[:stream_id] || context["stream_id"] || "unknown")
    rule_name = to_string(context[:rule_name] || context["rule_name"] || "联动规则")
    message = to_string(action["message"] || "") |> String.trim()
    summary = if message != "", do: message, else: rule_name
    model = to_string(context[:model] || context["model"] || "")
    model_name = if model != "", do: Web.ModelLoader.model_name(model), else: rule_name

    payload = %{
      event_id: "rule_#{context[:rule_id] || "x"}_#{System.system_time(:millisecond)}",
      stream_id: stream_id,
      model: model,
      model_name: model_name,
      alert_type: rule_name,
      alert_name: rule_name,
      alert_level: level,
      count: length(context[:detections] || context["detections"] || []),
      alert_summary: summary,
      detections: context[:detections] || context["detections"] || [],
      timestamp: System.system_time(:millisecond)
    }

    if Process.whereis(Web.PubSub) do
      Phoenix.PubSub.broadcast(Web.PubSub, "alerts", {:alert, payload})
    end

    Logger.info("[rules:action] 规则 [#{rule_name}] 触发告警 (#{level}): #{summary}")
  end

  defp run_action(%{"type" => "webhook"} = action, context) do
    url = to_string(action["url"] || "") |> String.trim()

    if url == "" do
      Logger.warning("[rules:action] webhook 缺少 url，跳过")
    else
      body = %{
        rule_id: context[:rule_id] || context["rule_id"],
        rule_name: context[:rule_name] || context["rule_name"],
        stream_id: context[:stream_id] || context["stream_id"],
        branch: context[:branch] || context["branch"] || "then",
        detections: context[:detections] || context["detections"] || [],
        timestamp: System.system_time(:millisecond)
      }

      case Req.post(url, json: body, receive_timeout: 3000, retry: false) do
        {:ok, %Req.Response{status: status}} when status in 200..299 ->
          Logger.info("[rules:action] webhook 推送成功 -> #{url} (status=#{status})")

        {:ok, %Req.Response{status: status}} ->
          Logger.warning("[rules:action] webhook 异常响应 -> #{url} (status=#{status})")

        {:error, reason} ->
          Logger.warning("[rules:action] webhook 推送失败 -> #{url}: #{inspect(reason)}")
      end
    end
  end

  defp run_action(other, _context) do
    Logger.warning("[rules:action] 未知动作类型，跳过: #{inspect(other)}")
  end
end
