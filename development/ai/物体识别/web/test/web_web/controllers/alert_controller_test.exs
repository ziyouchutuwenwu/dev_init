defmodule WebWeb.AlertControllerTest do
  use WebWeb.ConnCase, async: false

  alias Web.Orm.Query.Streams
  alias Web.Orm.Query.Settings

  setup do
    Streams.replace_all_streams([
      %{
        stream_id: "cam_active",
        rtsp_url: "rtsp://127.0.0.1:8554/live",
        title: "Active Camera",
        enabled: true,
        model: "anfang",
        position: 1,
        zone_config: ~s({"points":[]})
      },
      %{
        stream_id: "cam_disabled",
        rtsp_url: "rtsp://127.0.0.1:8554/live2",
        title: "Disabled Camera",
        enabled: false,
        position: 2,
        zone_config: ~s({"points":[]})
      }
    ])
    Settings.set_selected_classes(["person", "no-hardhat", "license_plate"])
    :ok
  end

  test "POST /api/alert ignores disabled stream", %{conn: conn} do
    payload = %{
      "stream_id" => "cam_disabled",
      "model" => Web.ModelLoader.first_model_id(),
      "detections" => [%{"label" => "person", "confidence" => 0.9}]
    }

    conn = post(conn, ~p"/api/alert", payload)
    assert res = json_response(conn, 200)
    assert res["status"] == "ignored"
    assert res["reason"] == "stream detection disabled"
  end

  test "POST /api/alert handles unified alert payload and broadcasts", %{conn: conn} do
    Phoenix.PubSub.subscribe(Web.PubSub, "alerts")

    payload = %{
      "event_id" => "evt_1710000000_cam_active",
      "stream_id" => "cam_active",
      "timestamp" => 1_710_000_000,
      "model" => "anfang",
      "alert_type" => "no_hardhat",
      "alert_name" => "未戴安全帽",
      "alert_level" => "warning",
      "frame_info" => %{
        "width" => 1920,
        "height" => 1080,
        "frame_idx" => 100,
        "pts_ms" => 3333
      },
      "detections" => [
        %{
          "track_id" => 1,
          "class" => "person",
          "label" => "no-hardhat",
          "confidence" => 0.92,
          "box" => [100, 200, 300, 400],
          "rel_box" => [0.1, 0.2, 0.3, 0.4],
          "extra" => %{
            "rule_id" => "rule_hardhat",
            "rule_name" => "未戴安全帽"
          }
        }
      ]
    }

    conn = post(conn, ~p"/api/alert", payload)
    assert res = json_response(conn, 200)
    assert res["status"] == "ok"
    assert res["received"] == true

    assert_receive {:alert, alert_msg}
    assert alert_msg.stream_id == "cam_active"
    assert alert_msg.model == "anfang"
    assert alert_msg.model_name == Web.ModelLoader.model_name("anfang")
    assert alert_msg.alert_level == "warning"
    assert alert_msg.count == 1
  end
end
