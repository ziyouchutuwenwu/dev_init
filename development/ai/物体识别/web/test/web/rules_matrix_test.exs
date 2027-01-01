defmodule Web.Rules.MatrixTest do
  use WebWeb.ConnCase, async: false

  alias Web.Orm.Query.Rules
  alias Web.Orm.Query.Streams

  setup do
    Web.Repo.delete_all(Web.Orm.Entity.Rule)
    Web.Repo.delete_all(Web.Orm.Entity.PlcDevice)

    Streams.replace_all_streams([
      %{
        stream_id: "matrix_cam",
        rtsp_url: "rtsp://127.0.0.1:8554/matrix",
        title: "Matrix Test Camera",
        enabled: true,
        model: "industry",
        position: 1
      }
    ])

    Phoenix.PubSub.subscribe(Web.PubSub, "alerts")
    :ok
  end

  defp eval(detections) do
    Web.Rules.Engine.evaluate_alert("matrix_cam", %{
      "model_id" => "industry",
      "detections" => detections
    })
  end

  defp reset_all(rules) do
    Enum.each(rules, &Web.Rules.Engine.reset_rule_state(&1.id))
  end

  test "1. 同帧 ALL (AND)：三者齐套才触发，缺任一不触发" do
    {:ok, r} =
      Rules.create_rule(%{
        name: "同帧ALL",
        stream_id: "matrix_cam",
        enabled: true,
        cooldown_sec: 0,
        condition: %{
          "op" => "all",
          "items" => [
            %{"type" => "class_present", "label" => "Hardhat"},
            %{"type" => "class_present", "label" => "Mask"},
            %{"type" => "class_present", "label" => "Safety Vest"}
          ]
        },
        then_actions: [%{"type" => "alert", "level" => "info", "message" => "hit_all"}]
      })

    reset_all([r])

    eval([%{"label" => "Hardhat"}, %{"label" => "Mask"}])
    refute_receive {:alert, %{alert_summary: "hit_all"}}, 100

    eval([%{"label" => "Hardhat"}, %{"label" => "Mask"}, %{"label" => "Safety Vest"}])
    assert_receive {:alert, %{alert_summary: "hit_all"}}, 500
  end

  test "2. 同帧 ANY (OR)：任一命中即触发，全无不触发" do
    {:ok, r} =
      Rules.create_rule(%{
        name: "同帧ANY",
        stream_id: "matrix_cam",
        enabled: true,
        cooldown_sec: 0,
        condition: %{
          "op" => "any",
          "items" => [
            %{"type" => "class_present", "label" => "Hardhat"},
            %{"type" => "class_present", "label" => "Mask"}
          ]
        },
        then_actions: [%{"type" => "alert", "level" => "info", "message" => "hit_any"}]
      })

    reset_all([r])

    eval([%{"label" => "Safety Vest"}])
    refute_receive {:alert, %{alert_summary: "hit_any"}}, 100

    eval([%{"label" => "Mask"}])
    assert_receive {:alert, %{alert_summary: "hit_any"}}, 500
  end

  test "3. 数量比较符组合：=1 / >=2 / <=2 / 介于2~3" do
    {:ok, r_eq} =
      Rules.create_rule(%{
        name: "eq1",
        stream_id: "matrix_cam",
        enabled: true,
        cooldown_sec: 0,
        condition: %{"op" => "all", "items" => [%{"type" => "class_present", "label" => "Hardhat", "min_count" => 1, "max_count" => 1}]},
        then_actions: [%{"type" => "alert", "level" => "info", "message" => "eq1"}]
      })

    {:ok, r_gte} =
      Rules.create_rule(%{
        name: "gte2",
        stream_id: "matrix_cam",
        enabled: true,
        cooldown_sec: 0,
        condition: %{"op" => "all", "items" => [%{"type" => "class_present", "label" => "Mask", "min_count" => 2}]},
        then_actions: [%{"type" => "alert", "level" => "info", "message" => "gte2"}]
      })

    {:ok, r_between} =
      Rules.create_rule(%{
        name: "between23",
        stream_id: "matrix_cam",
        enabled: true,
        cooldown_sec: 0,
        condition: %{"op" => "all", "items" => [%{"type" => "class_present", "label" => "Safety Vest", "min_count" => 2, "max_count" => 3}]},
        then_actions: [%{"type" => "alert", "level" => "info", "message" => "between23"}]
      })

    reset_all([r_eq, r_gte, r_between])

    # Hardhat: 1 hits, 2 does not
    eval([%{"label" => "Hardhat"}])
    assert_receive {:alert, %{alert_summary: "eq1"}}, 300
    eval([%{"label" => "Hardhat"}, %{"label" => "Hardhat"}])
    refute_receive {:alert, %{alert_summary: "eq1"}}, 100

    # Mask: 1 does not, 2 hits, 3 hits
    eval([%{"label" => "Mask"}])
    refute_receive {:alert, %{alert_summary: "gte2"}}, 100
    eval([%{"label" => "Mask"}, %{"label" => "Mask"}])
    assert_receive {:alert, %{alert_summary: "gte2"}}, 300
    eval([%{"label" => "Mask"}, %{"label" => "Mask"}, %{"label" => "Mask"}])
    assert_receive {:alert, %{alert_summary: "gte2"}}, 300

    # Safety Vest: 1 does not, 2 hits, 3 hits, 4 does not
    eval([%{"label" => "Safety Vest"}])
    refute_receive {:alert, %{alert_summary: "between23"}}, 100
    eval([%{"label" => "Safety Vest"}, %{"label" => "Safety Vest"}])
    assert_receive {:alert, %{alert_summary: "between23"}}, 300
    eval([%{"label" => "Safety Vest"}, %{"label" => "Safety Vest"}, %{"label" => "Safety Vest"}])
    assert_receive {:alert, %{alert_summary: "between23"}}, 300
    eval(List.duplicate(%{"label" => "Safety Vest"}, 4))
    refute_receive {:alert, %{alert_summary: "between23"}}, 100
  end

  test "4. SEQ 顺序接力：全排列测试 (正序触发，反序/乱序不触发，同帧触发)" do
    {:ok, a} =
      Rules.create_rule(%{
        name: "A_安全帽",
        stream_id: "matrix_cam",
        enabled: true,
        cooldown_sec: 2,
        condition: %{"op" => "all", "items" => [%{"type" => "class_present", "label" => "Hardhat"}]},
        then_actions: []
      })

    {:ok, b} =
      Rules.create_rule(%{
        name: "B_口罩",
        stream_id: "matrix_cam",
        enabled: true,
        cooldown_sec: 2,
        condition: %{"op" => "all", "items" => [%{"type" => "class_present", "label" => "Mask"}]},
        then_actions: []
      })

    {:ok, c} =
      Rules.create_rule(%{
        name: "C_工作服",
        stream_id: "matrix_cam",
        enabled: true,
        cooldown_sec: 2,
        condition: %{"op" => "all", "items" => [%{"type" => "class_present", "label" => "Safety Vest"}]},
        then_actions: []
      })

    {:ok, seq} =
      Rules.create_rule(%{
        name: "SEQ_ABC",
        stream_id: "matrix_cam",
        enabled: true,
        cooldown_sec: 0,
        condition: %{
          "op" => "seq",
          "items" => [
            %{"type" => "rule_hit", "rule_id" => to_string(a.id)},
            %{"type" => "rule_hit", "rule_id" => to_string(b.id)},
            %{"type" => "rule_hit", "rule_id" => to_string(c.id)}
          ]
        },
        then_actions: [%{"type" => "alert", "level" => "warning", "message" => "seq_abc"}]
      })

    all_rules = [a, b, c, seq]

    # 错误排列必须都不触发
    invalid_orders = [
      ["Hardhat", "Safety Vest", "Mask"],
      ["Mask", "Hardhat", "Safety Vest"],
      ["Mask", "Safety Vest", "Hardhat"],
      ["Safety Vest", "Hardhat", "Mask"],
      ["Safety Vest", "Mask", "Hardhat"]
    ]

    for order <- invalid_orders do
      reset_all(all_rules)

      for label <- order do
        eval([%{"label" => label}])
      end

      refute_receive {:alert, %{alert_summary: "seq_abc"}}, 80
    end

    # 正确顺序 A -> B -> C 必须触发
    reset_all(all_rules)
    eval([%{"label" => "Hardhat"}])
    eval([%{"label" => "Mask"}])
    eval([%{"label" => "Safety Vest"}])
    assert_receive {:alert, %{alert_summary: "seq_abc"}}, 500

    # 同一帧同时出现 A+B+C 必须触发（无 1ms 竞态）
    reset_all(all_rules)
    eval([%{"label" => "Hardhat"}, %{"label" => "Mask"}, %{"label" => "Safety Vest"}])
    assert_receive {:alert, %{alert_summary: "seq_abc"}}, 500
  end

  test "5. SEQ 超时重置与接力恢复：超时作废，重新按顺序可再次触发" do
    {:ok, a} =
      Rules.create_rule(%{
        name: "A",
        stream_id: "matrix_cam",
        enabled: true,
        cooldown_sec: 1,
        condition: %{"op" => "all", "items" => [%{"type" => "class_present", "label" => "Hardhat"}]},
        then_actions: []
      })

    {:ok, b} =
      Rules.create_rule(%{
        name: "B",
        stream_id: "matrix_cam",
        enabled: true,
        cooldown_sec: 1,
        condition: %{"op" => "all", "items" => [%{"type" => "class_present", "label" => "Mask"}]},
        then_actions: []
      })

    {:ok, c} =
      Rules.create_rule(%{
        name: "C",
        stream_id: "matrix_cam",
        enabled: true,
        cooldown_sec: 1,
        condition: %{"op" => "all", "items" => [%{"type" => "class_present", "label" => "Safety Vest"}]},
        then_actions: []
      })

    {:ok, seq} =
      Rules.create_rule(%{
        name: "SEQ_超时",
        stream_id: "matrix_cam",
        enabled: true,
        cooldown_sec: 0,
        condition: %{
          "op" => "seq",
          "items" => [
            %{"type" => "rule_hit", "rule_id" => to_string(a.id)},
            %{"type" => "rule_hit", "rule_id" => to_string(b.id)},
            %{"type" => "rule_hit", "rule_id" => to_string(c.id)}
          ]
        },
        then_actions: [%{"type" => "alert", "level" => "warning", "message" => "seq_timeout_ok"}]
      })

    reset_all([a, b, c, seq])

    # A 命中后等待超过 1s -> B/C 不触发
    eval([%{"label" => "Hardhat"}])
    Process.sleep(1150)
    eval([%{"label" => "Mask"}])
    eval([%{"label" => "Safety Vest"}])
    refute_receive {:alert, %{alert_summary: "seq_timeout_ok"}}, 150

    # 立刻重新走一遍完整接力 A(0ms) -> B(600ms) -> C(1200ms) -> 触发
    eval([%{"label" => "Hardhat"}])
    Process.sleep(600)
    eval([%{"label" => "Mask"}])
    Process.sleep(600)
    eval([%{"label" => "Safety Vest"}])
    assert_receive {:alert, %{alert_summary: "seq_timeout_ok"}}, 500
  end

  test "6. 组合规则：有人且未戴安全帽 (class_present + class_absent)" do
    {:ok, r} =
      Rules.create_rule(%{
        name: "未戴安全帽",
        stream_id: "matrix_cam",
        enabled: true,
        cooldown_sec: 0,
        condition: %{
          "op" => "all",
          "items" => [
            %{"type" => "class_present", "label" => "Person"},
            %{"type" => "class_absent", "label" => "Hardhat"}
          ]
        },
        then_actions: [%{"type" => "alert", "level" => "warning", "message" => "no_hat"}]
      })

    reset_all([r])

    eval([%{"label" => "Person"}, %{"label" => "Hardhat"}])
    refute_receive {:alert, %{alert_summary: "no_hat"}}, 100

    eval([%{"label" => "Person"}])
    assert_receive {:alert, %{alert_summary: "no_hat"}}, 500
  end
end
