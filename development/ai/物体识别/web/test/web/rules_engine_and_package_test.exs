defmodule Web.Rules.EngineAndPackageTest do
  use WebWeb.ConnCase, async: false

  alias Web.Orm.Query.PlcDevices
  alias Web.Orm.Query.Rules
  alias Web.Orm.Query.Streams
  alias Web.ProjectPackage

  setup do
    Web.Repo.delete_all(Web.Orm.Entity.Rule)
    Web.Repo.delete_all(Web.Orm.Entity.PlcDevice)

    Streams.replace_all_streams([
      %{
        stream_id: "cam_rule",
        rtsp_url: "rtsp://127.0.0.1:8554/live",
        title: "Rule Camera",
        enabled: true,
        model: "anfang",
        position: 1
      }
    ])

    :ok
  end

  test "engine evaluates matching rule, broadcasts THEN alert, and respects cooldown" do
    Phoenix.PubSub.subscribe(Web.PubSub, "alerts")

    {:ok, rule} =
      Rules.create_rule(%{
        name: "人员告警测试",
        stream_id: "cam_rule",
        enabled: true,
        priority: 10,
        cooldown_sec: 5,
        else_mode: "on_event",
        condition: %{"op" => "all", "items" => [%{"type" => "class_present", "label" => "person"}]},
        then_actions: [%{"type" => "alert", "level" => "warning", "message" => "检测到人员"}],
        else_actions: [%{"type" => "alert", "level" => "info", "message" => "未命中人员"}]
      })

    Web.Rules.Engine.reset_rule_state(rule.id)

    # First hit fires THEN
    {:ok, 1} =
      Web.Rules.Engine.evaluate_alert("cam_rule", %{
        "model_id" => "anfang",
        "detections" => [%{"label" => "person", "confidence" => 0.9}]
      })

    assert_receive {:alert, %{alert_summary: "检测到人员", alert_level: "warning"}}, 1000

    # Immediate second hit is suppressed by cooldown
    {:ok, 1} =
      Web.Rules.Engine.evaluate_alert("cam_rule", %{
        "model_id" => "anfang",
        "detections" => [%{"label" => "person", "confidence" => 0.9}]
      })

    refute_receive {:alert, %{alert_summary: "检测到人员"}}, 200

    # Non-matching event triggers on_event ELSE
    {:ok, 1} =
      Web.Rules.Engine.evaluate_alert("cam_rule", %{
        "model_id" => "anfang",
        "detections" => [%{"label" => "car", "confidence" => 0.9}]
      })

    assert_receive {:alert, %{alert_summary: "未命中人员", alert_level: "info"}}, 1000
  end

  test "project package export/import roundtrip restores plc_operations, streams, and rules", %{conn: conn} do
    {:ok, _} =
      PlcDevices.create_device(%{
        operation_id: "op_1",
        name: "剔除",
        protocol: "modbus_tcp",
        enabled: false,
        conn_config: %{"ip" => "192.168.1.10", "port" => "502", "slave_id" => "1"}
      })

    {:ok, _} =
      Rules.create_rule(%{
        name: "导出测试规则",
        stream_id: "cam_rule",
        enabled: true,
        priority: 50,
        cooldown_sec: 2,
        condition: %{"op" => "all", "items" => [%{"type" => "class_present", "label" => "person"}]},
        then_actions: [%{"type" => "alert", "level" => "info", "message" => "ok"}],
        else_actions: []
      })

    export_conn = get(conn, ~p"/api/package/export")
    assert export_conn.status == 200
    bundle = Jason.decode!(export_conn.resp_body)
    assert length(bundle["plc_operations"]) == 1
    assert length(bundle["rules"]) == 1

    Web.Repo.delete_all(Web.Orm.Entity.Rule)
    Web.Repo.delete_all(Web.Orm.Entity.PlcDevice)

    assert {:ok, counts} = ProjectPackage.import_map(bundle)
    assert counts.plc_operations == 1
    assert counts.rules == 1
    assert PlcDevices.get_device_by_operation_id("op_1").name == "剔除"
  end

  test "sequential rule1 then rule2 triggers composite rule_hit rule once and consumes hits" do
    Phoenix.PubSub.subscribe(Web.PubSub, "alerts")

    {:ok, r1} =
      Rules.create_rule(%{
        name: "规则1",
        stream_id: "cam_rule",
        enabled: true,
        cooldown_sec: 2,
        condition: %{
          "op" => "all",
          "items" => [
            %{"type" => "class_present", "label" => "person"},
            %{"type" => "class_present", "label" => "Hardhat"}
          ]
        },
        then_actions: []
      })

    {:ok, r2} =
      Rules.create_rule(%{
        name: "规则2",
        stream_id: "cam_rule",
        enabled: true,
        cooldown_sec: 3,
        condition: %{
          "op" => "all",
          "items" => [
            %{"type" => "class_present", "label" => "Mask"},
            %{"type" => "class_present", "label" => "NO-Safety Vest"}
          ]
        },
        then_actions: []
      })

    {:ok, trigger} =
      Rules.create_rule(%{
        name: "触发",
        stream_id: "cam_rule",
        enabled: true,
        cooldown_sec: 0,
        condition: %{
          "op" => "all",
          "items" => [
            %{"type" => "rule_hit", "rule_id" => to_string(r1.id)},
            %{"type" => "rule_hit", "rule_id" => to_string(r2.id)}
          ]
        },
        then_actions: [%{"type" => "alert", "level" => "warning", "message" => "组合触发成功"}]
      })

    Web.Rules.Engine.reset_rule_state(r1.id)
    Web.Rules.Engine.reset_rule_state(r2.id)
    Web.Rules.Engine.reset_rule_state(trigger.id)

    # Frame 1: only rule 1 matches -> must NOT fire trigger
    {:ok, 3} =
      Web.Rules.Engine.evaluate_alert("cam_rule", %{
        "model_id" => "anfang",
        "detections" => [%{"label" => "person"}, %{"label" => "Hardhat"}]
      })

    refute_receive {:alert, %{alert_summary: "组合触发成功"}}, 200

    # Frame 2: rule 2 matches within rule 1's 2s window -> MUST fire trigger
    {:ok, 3} =
      Web.Rules.Engine.evaluate_alert("cam_rule", %{
        "model_id" => "anfang",
        "detections" => [%{"label" => "Mask"}, %{"label" => "NO-Safety Vest"}]
      })

    assert_receive {:alert, %{alert_summary: "组合触发成功"}}, 1000

    # Frame 3: rule 2 matches again immediately -> consumed hit prevents double-fire
    {:ok, 3} =
      Web.Rules.Engine.evaluate_alert("cam_rule", %{
        "model_id" => "anfang",
        "detections" => [%{"label" => "Mask"}, %{"label" => "NO-Safety Vest"}]
      })

    refute_receive {:alert, %{alert_summary: "组合触发成功"}}, 200
  end

  test "PLC and Rules LiveViews mount and render", %{conn: conn} do
    {:ok, _plc_view, plc_html} = live(conn, ~p"/plc")
    assert plc_html =~ "PLC 操作列表"

    {:ok, _rules_view, rules_html} = live(conn, ~p"/rules")
    assert rules_html =~ "视觉联动规则"
  end

  test "rules page renders tree structure and supports moving rules up and down", %{conn: conn} do
    {:ok, r1} =
      Rules.create_rule(%{
        name: "第一条规则",
        stream_id: "cam_rule",
        enabled: true,
        priority: 100,
        condition: %{"op" => "all", "items" => [%{"type" => "class_present", "label" => "person"}]},
        then_actions: []
      })

    {:ok, r2} =
      Rules.create_rule(%{
        name: "第二条规则",
        stream_id: "cam_rule",
        enabled: true,
        priority: 100,
        condition: %{"op" => "all", "items" => [%{"type" => "rule_hit", "rule_id" => to_string(r1.id)}]},
        then_actions: []
      })

    {:ok, _view, html} = live(conn, ~p"/rules")
    assert html =~ "rules-tree"
    assert html =~ "第一条规则"
    assert html =~ "第二条规则"
    # 第一条规则已被第二条规则引用，在树中只渲染一次（位于第二条规则下面）
    assert length(String.split(html, "第一条规则")) == 2

    # 独立的第三条规则与第二条规则同为顶层节点，支持上下移动
    {:ok, r3} =
      Rules.create_rule(%{
        name: "第三条规则",
        stream_id: "cam_rule",
        enabled: true,
        priority: 100,
        condition: %{"op" => "all", "items" => [%{"type" => "class_present", "label" => "car"}]},
        then_actions: []
      })

    {:ok, view2, _html2} = live(conn, ~p"/rules")

    # 上移第三条规则，顺序应变为 [r1, r3, r2]
    view2
    |> element("button[phx-click='move_rule'][phx-value-id='#{r3.id}'][phx-value-dir='up']")
    |> render_click()

    assert Enum.map(Rules.list_rules_by_stream("cam_rule"), & &1.id) == [r1.id, r3.id, r2.id]

    # 下移第三条规则，顺序恢复为 [r1, r2, r3]
    view2
    |> element("button[phx-click='move_rule'][phx-value-id='#{r3.id}'][phx-value-dir='down']")
    |> render_click()

    assert Enum.map(Rules.list_rules_by_stream("cam_rule"), & &1.id) == [r1.id, r2.id, r3.id]
  end

  test "config page supports binding and unbinding PLC operations to channel rules", %{conn: conn} do
    {:ok, _op} =
      PlcDevices.create_device(%{
        operation_id: "op_kick",
        name: "剔除气缸",
        protocol: "modbus_tcp",
        enabled: false,
        conn_config: %{"ip" => "192.168.1.10", "port" => "502", "slave_id" => "1"}
      })

    {:ok, rule} =
      Rules.create_rule(%{
        name: "人员触发剔除",
        stream_id: "cam_rule",
        enabled: true,
        condition: %{"op" => "all", "items" => [%{"type" => "class_present", "label" => "person"}]},
        then_actions: []
      })

    {:ok, view, _html} = live(conn, ~p"/config")

    # 点击「配置行为」面板，初始未添加绑定时不列出所有规则/PLC
    behavior_html =
      view
      |> element("button[phx-click='select_stream_to_config'][phx-value-index='0'][phx-value-panel='behavior']")
      |> render_click()

    assert has_element?(view, "#stream-behavior-panel")
    refute has_element?(view, "#plc-notify-panel-0")
    assert behavior_html =~ "当前通道暂未添加任何行为绑定"

    # 点击「添加」新增一行可编辑绑定，选择规则和 PLC 操作后自动持久化
    view
    |> element("#btn-add-behavior-binding")
    |> render_click()

    assert has_element?(view, "select[name='bindings[0][rule_id]']")
    assert has_element?(view, "select[name='bindings[0][operation_id]']")

    view
    |> element("#config-form")
    |> render_change(%{"bindings" => %{"0" => %{"rule_id" => to_string(rule.id), "operation_id" => "op_kick"}}})

    updated = Rules.get_rule(rule.id)
    assert Rules.decode_then_actions(updated) == [%{"type" => "plc_write", "operation_id" => "op_kick"}]

    # 删除绑定
    view
    |> element("button[phx-click='remove_behavior_row'][phx-value-idx='0']")
    |> render_click()

    unbound = Rules.get_rule(rule.id)
    assert Rules.decode_then_actions(unbound) == []
  end

  test "seq combinator enforces ordered rule_hit sequence (r1 -> r2 fires, r2 -> r1 does not)" do
    Phoenix.PubSub.subscribe(Web.PubSub, "alerts")

    {:ok, r1} =
      Rules.create_rule(%{
        name: "盒子",
        stream_id: "cam_rule",
        enabled: true,
        cooldown_sec: 5,
        condition: %{"op" => "all", "items" => [%{"type" => "class_present", "label" => "box"}]},
        then_actions: []
      })

    {:ok, r2} =
      Rules.create_rule(%{
        name: "钉子3个",
        stream_id: "cam_rule",
        enabled: true,
        cooldown_sec: 5,
        condition: %{
          "op" => "all",
          "items" => [%{"type" => "class_present", "label" => "nail", "min_count" => 3, "max_count" => 3}]
        },
        then_actions: []
      })

    {:ok, seq_rule} =
      Rules.create_rule(%{
        name: "先盒后钉",
        stream_id: "cam_rule",
        enabled: true,
        cooldown_sec: 0,
        condition: %{
          "op" => "seq",
          "items" => [
            %{"type" => "rule_hit", "rule_id" => to_string(r1.id)},
            %{"type" => "rule_hit", "rule_id" => to_string(r2.id)}
          ]
        },
        then_actions: [%{"type" => "alert", "level" => "warning", "message" => "顺序触发成功"}]
      })

    Web.Rules.Engine.reset_rule_state(r1.id)
    Web.Rules.Engine.reset_rule_state(r2.id)
    Web.Rules.Engine.reset_rule_state(seq_rule.id)

    # 错误顺序：先出现 3 个钉子，再出现盒子 -> 不应触发
    {:ok, 3} =
      Web.Rules.Engine.evaluate_alert("cam_rule", %{
        "model_id" => "anfang",
        "detections" => [%{"label" => "nail"}, %{"label" => "nail"}, %{"label" => "nail"}]
      })

    Process.sleep(15)

    {:ok, 3} =
      Web.Rules.Engine.evaluate_alert("cam_rule", %{
        "model_id" => "anfang",
        "detections" => [%{"label" => "box"}]
      })

    refute_receive {:alert, %{alert_summary: "顺序触发成功"}}, 200

    # 清空后按正确顺序：先盒子，再恰好 3 个钉子 -> 应触发
    Web.Rules.Engine.reset_rule_state(r1.id)
    Web.Rules.Engine.reset_rule_state(r2.id)
    Web.Rules.Engine.reset_rule_state(seq_rule.id)

    {:ok, 3} =
      Web.Rules.Engine.evaluate_alert("cam_rule", %{
        "model_id" => "anfang",
        "detections" => [%{"label" => "box"}]
      })

    Process.sleep(15)

    {:ok, 3} =
      Web.Rules.Engine.evaluate_alert("cam_rule", %{
        "model_id" => "anfang",
        "detections" => [%{"label" => "nail"}, %{"label" => "nail"}, %{"label" => "nail"}]
      })

    assert_receive {:alert, %{alert_summary: "顺序触发成功"}}, 1000
  end

  test "seq relay state machine advances step-by-step and expires per step deadline" do
    Phoenix.PubSub.subscribe(Web.PubSub, "alerts")

    {:ok, a} =
      Rules.create_rule(%{
        name: "A",
        stream_id: "cam_rule",
        enabled: true,
        cooldown_sec: 1,
        condition: %{"op" => "all", "items" => [%{"type" => "class_present", "label" => "box"}]},
        then_actions: []
      })

    {:ok, b} =
      Rules.create_rule(%{
        name: "B",
        stream_id: "cam_rule",
        enabled: true,
        cooldown_sec: 1,
        condition: %{"op" => "all", "items" => [%{"type" => "class_present", "label" => "nail"}]},
        then_actions: []
      })

    {:ok, c} =
      Rules.create_rule(%{
        name: "C",
        stream_id: "cam_rule",
        enabled: true,
        cooldown_sec: 1,
        condition: %{"op" => "all", "items" => [%{"type" => "class_present", "label" => "wrench"}]},
        then_actions: []
      })

    {:ok, seq_rule} =
      Rules.create_rule(%{
        name: "ABC接力",
        stream_id: "cam_rule",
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
        then_actions: [%{"type" => "alert", "level" => "warning", "message" => "接力触发成功"}]
      })

    Enum.each([a, b, c, seq_rule], &Web.Rules.Engine.reset_rule_state(&1.id))

    # t=0: A hits (deadline for B = t+1000ms)
    {:ok, 4} = Web.Rules.Engine.evaluate_alert("cam_rule", %{"model_id" => "anfang", "detections" => [%{"label" => "box"}]})
    # t=650ms: B hits (within A's 1s; deadline for C = t+1000ms = 1650ms)
    Process.sleep(650)
    {:ok, 4} = Web.Rules.Engine.evaluate_alert("cam_rule", %{"model_id" => "anfang", "detections" => [%{"label" => "nail"}]})
    refute_receive {:alert, %{alert_summary: "接力触发成功"}}, 50
    # t=1300ms: A's original 1s window has already elapsed, but B's 1s window is still active -> MUST TRIGGER!
    Process.sleep(600)
    {:ok, 4} = Web.Rules.Engine.evaluate_alert("cam_rule", %{"model_id" => "anfang", "detections" => [%{"label" => "wrench"}]})
    assert_receive {:alert, %{alert_summary: "接力触发成功"}}, 1000

    # Timeout case: A hits, wait > 1s, then B and C hit -> must NOT trigger
    Enum.each([a, b, c, seq_rule], &Web.Rules.Engine.reset_rule_state(&1.id))
    {:ok, 4} = Web.Rules.Engine.evaluate_alert("cam_rule", %{"model_id" => "anfang", "detections" => [%{"label" => "box"}]})
    Process.sleep(1150)
    {:ok, 4} = Web.Rules.Engine.evaluate_alert("cam_rule", %{"model_id" => "anfang", "detections" => [%{"label" => "nail"}]})
    {:ok, 4} = Web.Rules.Engine.evaluate_alert("cam_rule", %{"model_id" => "anfang", "detections" => [%{"label" => "wrench"}]})
    refute_receive {:alert, %{alert_summary: "接力触发成功"}}, 200
  end
end
