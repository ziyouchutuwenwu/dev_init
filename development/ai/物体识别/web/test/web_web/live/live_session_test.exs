defmodule WebWeb.LiveSessionTest do
  use WebWeb.ConnCase, async: false

  alias Web.Orm.Query.Settings
  alias Web.Orm.Query.Streams

  setup do
    Settings.set_gateway_url("http://192.168.88.20:8181")
    Settings.set_alert_callback_url("http://192.168.88.1:4000/api/alert")
    Settings.set_alert_cooldown_sec("2")
    Settings.set_alert_timeout_sec("5")

    Streams.replace_all_streams([
      %{
        stream_id: "cam_1",
        rtsp_url: "rtsp://192.168.88.20:8554/live1",
        title: "通道 1: cam_1",
        model: "gen",
        enabled: true
      },
      %{
        stream_id: "cam_2",
        rtsp_url: "rtsp://192.168.88.20:8554/live2",
        title: "通道 2: cam_2",
        enabled: true
      }
    ])

    :ok
  end

  test "renders monitor page on / and contains live navigation links", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/")

    assert html =~ "视觉检测"
    assert html =~ "cam_1"
    assert html =~ "cam_2"
    assert has_element?(view, "#nav-monitor")
    assert has_element?(view, "#nav-config")
  end

  test "renders config page on /config and contains stream rows", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/config")

    assert html =~ "系统配置"
    assert html =~ "cam_1"
    assert html =~ "cam_2"
    assert has_element?(view, "#server-base-url")
    assert has_element?(view, "#alert-callback-url")
    assert has_element?(view, "#btn-add-stream-row")
    assert has_element?(view, "#btn-global-save")

    # 验证初始状态不默认选择第一个流，未选择时不渲染具体的类别列表面板
    assert html =~ "未选择要配置类别的通道"
    assert html =~ "配置类别"
    refute html =~ "正在配置"

    # 点击配置类别后，面板展开对应通道类别，且按钮文字依然保持“配置类别”，不会变成“正在配置”
    html_after =
      view
      |> element("button[phx-click='select_stream_to_config'][phx-value-index='0']")
      |> render_click()

    assert html_after =~ "cam_1"
    assert html_after =~ "配置类别"
    refute html_after =~ "正在配置"
  end

  test "can navigate between monitor and config using live_session links without reloading", %{conn: conn} do
    {:ok, monitor_view, _html} = live(conn, ~p"/")

    {:ok, config_view, html_config} =
      monitor_view
      |> element("#nav-config")
      |> render_click()
      |> follow_redirect(conn, ~p"/config")

    assert html_config =~ "系统配置"

    {:ok, _monitor_view_again, html_monitor} =
      config_view
      |> element("#nav-monitor")
      |> render_click()
      |> follow_redirect(conn, ~p"/")

    assert html_monitor =~ "视觉检测"
  end

  test "save_global validates inputs and persists to database", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/config")

    invalid_params = %{
      "gateway_url" => "http://192.168.88.20:8181",
      "alert_callback_url" => "",
      "alert_cooldown_sec" => "1",
      "alert_timeout_sec" => "3",
      "streams" => %{
        "0" => %{"stream_id" => "", "rtsp_url" => "rtsp://test"}
      }
    }

    assert render_submit(view, :save_global, invalid_params) =~ "流标识不能为空"

    chinese_params = %{
      "gateway_url" => "http://192.168.88.20:8181",
      "alert_callback_url" => "",
      "alert_cooldown_sec" => "1",
      "alert_timeout_sec" => "3",
      "streams" => %{
        "0" => %{"stream_id" => "通道一", "rtsp_url" => "rtsp://test"}
      }
    }

    assert render_submit(view, :save_global, chinese_params) =~ "流标识 [通道一] 格式不合法"
    assert render_submit(view, :save_global, chinese_params) =~ "不允许中文"

    valid_params = %{
      "gateway_url" => "http://192.168.88.99:8181",
      "alert_callback_url" => "http://192.168.88.99:4000/alert",
      "alert_cooldown_sec" => "3",
      "alert_timeout_sec" => "6",
      "streams" => %{
        "0" => %{"stream_id" => "new_cam", "rtsp_url" => "rtsp://192.168.88.99:8554/live"}
      }
    }

    view |> element("button[phx-click='remove_stream'][phx-value-index='1']") |> render_click()

    view |> element("#config-form") |> render_submit(valid_params)

    assert Settings.get_gateway_url() == "http://192.168.88.99:8181"
    assert Settings.get_alert_callback_url() == "http://192.168.88.99:4000/alert"
    assert Settings.get_alert_cooldown_sec() == "3"
    assert Settings.get_alert_timeout_sec() == "6"
    streams = Streams.list_streams()
    assert length(streams) == 1
    assert Enum.any?(streams, &(&1.stream_id == "new_cam"))
  end

  test "clearing all classes for a stream and saving persists empty classes without reverting to default", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/config")

    # 1. 选中第 0 路流
    view
    |> element("button[phx-click='select_stream_to_config'][phx-value-index='0']")
    |> render_click()

    # 2. 点击清空全部类别
    html_cleared =
      view
      |> element("button[phx-click='clear_all_classes']")
      |> render_click()

    assert html_cleared =~ "已选 0 /"
    assert html_cleared =~ "0项"

    # 3. 点击应用保存
    save_params = %{
      "gateway_url" => "http://192.168.88.20:8181",
      "alert_callback_url" => "http://192.168.88.20:4000/alert",
      "alert_cooldown_sec" => "1",
      "alert_timeout_sec" => "3",
      "streams" => %{
        "0" => %{"stream_id" => "cam_1", "rtsp_url" => "rtsp://192.168.88.20:8554/cam_1", "model" => "gen", "enabled" => "true"},
        "1" => %{"stream_id" => "cam_2", "rtsp_url" => "rtsp://192.168.88.20:8554/cam_2", "model" => "gen", "enabled" => "true"}
      }
    }

    html_saved = view |> element("#config-form") |> render_submit(save_params)

    # 4. 验证保存后依然是已选 0 项，没有恢复成全选
    assert html_saved =~ "0项"
    assert html_saved =~ "已选 0 /"

    # 5. 从数据库读取并验证持久化的 zone_config 中的 target_classes 为空数组
    [first_stream | _] = Streams.list_streams()
    {:ok, zone_map} = Jason.decode(first_stream.zone_config)
    assert zone_map["target_classes"] == []

    # 6. 重新打开 /config 页面验证加载时也不会恢复为全选
    {:ok, _view2, html_reloaded} = live(conn, ~p"/config")
    assert html_reloaded =~ "0项"
  end

  test "monitor view receives :alert and displays dynamic model name in flash", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    render_hook(view, "stream_connected_state", %{"stream_id" => "cam_1", "connected" => true})

    send(
      view.pid,
      {:alert,
       %{
         stream_id: "cam_1",
         model: "gen",
         alert_summary: "person"
       }}
    )

    rendered = render(view)
    gen_name = Web.ModelLoader.model_name("gen")
    assert rendered =~ "【通道 cam_1 #{gen_name}】: person"
  end

  test "monitor view ignores alert if stream is not connected", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    send(
      view.pid,
      {:alert,
       %{
         stream_id: "cam_1",
         model: "gen",
         alert_summary: "person"
       }}
    )

    rendered = render(view)
    gen_name = Web.ModelLoader.model_name("gen")
    refute rendered =~ "【通道 cam_1 #{gen_name}】: person"
  end

  test "target cooldown allows setting independent cooldown per class and saving", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/config")

    # 1. 选中第 0 路流
    html_selected =
      view
      |> element("button[phx-click='select_stream_to_config'][phx-value-index='0']")
      |> render_click()

    assert html_selected =~ "cam_1"
    assert has_element?(view, "input[phx-value-class_id='person']")

    # 2. 修改 person 的冷却时间为 5 秒
    view
    |> element("input[phx-value-class_id='person']")
    |> render_change(%{"class_id" => "person", "value" => "5"})

    # 3. 保存并验证持久化到数据库
    save_params = %{
      "gateway_url" => "http://192.168.88.20:8181",
      "alert_callback_url" => "http://192.168.88.20:4000/alert",
      "alert_cooldown_sec" => "2",
      "alert_timeout_sec" => "3",
      "streams" => %{
        "0" => %{"stream_id" => "cam_1", "rtsp_url" => "rtsp://192.168.88.20:8554/cam_1", "model" => "gen", "enabled" => "true"},
        "1" => %{"stream_id" => "cam_2", "rtsp_url" => "rtsp://192.168.88.20:8554/cam_2", "model" => "gen", "enabled" => "true"}
      }
    }

    view |> element("#config-form") |> render_submit(save_params)

    # 4. 从数据库读取并验证持久化的 target_cooldowns
    [first_stream | _] = Streams.list_streams()
    {:ok, zone_map} = Jason.decode(first_stream.zone_config)
    assert is_map(zone_map["target_cooldowns"])
    assert zone_map["target_cooldowns"]["person"] == 5
  end

  test "config ui displays simplified '全检测模式告警间隔', hides timeout, and supports direct class_cooldowns submit", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/config")

    # 1. 验证标签命名为“全检测模式告警间隔:”，且单位“秒”在右侧
    assert html =~ "全检测模式告警间隔:"
    refute html =~ "最少间隔时间 (秒):"

    # 2. 验证“请求超时”不在前端显示，但有隐藏字段
    refute html =~ "请求超时 (秒):"
    assert html =~ "type=\"hidden\" name=\"alert_timeout_sec\""

    # 3. 选中第 0 路流并直接通过 class_cooldowns 表单提交专属冷却
    view
    |> element("button[phx-click='select_stream_to_config'][phx-value-index='0']")
    |> render_click()

    save_params = %{
      "gateway_url" => "http://192.168.88.20:8181",
      "alert_callback_url" => "http://192.168.88.20:4000/alert",
      "alert_cooldown_sec" => "4",
      "alert_timeout_sec" => "3",
      "streams" => %{
        "0" => %{"stream_id" => "cam_1", "rtsp_url" => "rtsp://192.168.88.20:8554/cam_1", "model" => "gen", "enabled" => "true"},
        "1" => %{"stream_id" => "cam_2", "rtsp_url" => "rtsp://192.168.88.20:8554/cam_2", "model" => "gen", "enabled" => "true"}
      },
      "class_cooldowns" => %{
        "car" => "8"
      }
    }

    view |> element("#config-form") |> render_submit(save_params)

    [first_stream | _] = Streams.list_streams()
    {:ok, zone_map} = Jason.decode(first_stream.zone_config)
    assert zone_map["target_cooldowns"]["car"] == 8

    # 4. 切换为全部检测模式（model 为空），验证文字精简无冗余重复
    all_detect_params = %{
      "gateway_url" => "http://192.168.88.20:8181",
      "alert_callback_url" => "http://192.168.88.20:4000/alert",
      "alert_cooldown_sec" => "4",
      "alert_timeout_sec" => "3",
      "streams" => %{
        "0" => %{"stream_id" => "cam_1", "rtsp_url" => "rtsp://192.168.88.20:8554/cam_1", "model" => "", "enabled" => "true"},
        "1" => %{"stream_id" => "cam_2", "rtsp_url" => "rtsp://192.168.88.20:8554/cam_2", "model" => "gen", "enabled" => "true"}
      }
    }
    view |> element("#config-form") |> render_submit(all_detect_params)
    rendered_all = render(view)
    assert rendered_all =~ "通道处于全部检测模式"
    assert rendered_all =~ "使用全检测模式告警间隔"
    # 验证去除了冗余啰嗦的长段落
    refute rendered_all =~ "当前通道处于“全部检测”模式，告警冷却统一采用顶部"
    refute rendered_all =~ "全部检测模式：告警冷却统一采用顶部【系统服务配置】中的【告警冷却】"
  end
end
