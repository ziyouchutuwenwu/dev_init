defmodule WebWeb.ConfigSyncControllerTest do
  use WebWeb.ConnCase, async: false

  alias Web.Orm.Query.Streams
  alias Web.Orm.Query.Settings

  setup do
    Settings.set_gateway_url("http://192.168.88.20:8181")
    Streams.replace_all_streams([
      %{
        stream_id: "test_cam",
        rtsp_url: "rtsp://192.168.88.20:8554/live",
        title: "Test Cam",
        model: "yolov8n",
        enabled: true,
        position: 1,
        zone_config: ~s({"points":[]})
      }
    ])
    :ok
  end

  test "POST /api/config/save-local saves settings and streams", %{conn: conn} do
    payload = %{
      "gateway_url" => "http://192.168.88.33:8181",
      "alert_callback_url" => "http://192.168.88.1:4000/alert",
      "alert_cooldown_sec" => "2",
      "alert_timeout_sec" => "5",
      "streams" => [
        %{
          "stream_id" => "cam_sync_1",
          "rtsp_url" => "rtsp://192.168.88.33:8554/live",
          "title" => "Sync Cam 1",
          "enabled" => true,
          "position" => 1
        }
      ]
    }

    conn = post(conn, ~p"/api/config/save-local", payload)
    assert response = json_response(conn, 200)
    assert response["success"] == true
    assert response["gateway_url"] == "http://192.168.88.33:8181"
    assert length(response["streams"]) == 1
  end

  test "GET and POST /api/zone/:stream_id", %{conn: conn} do
    conn_get = get(conn, ~p"/api/zone/test_cam")
    assert res_get = json_response(conn_get, 200)
    assert res_get["stream_id"] == "test_cam"
    assert res_get["config"] == %{"points" => []}

    conn_save = post(conn, ~p"/api/zone/test_cam", %{"config" => %{"roi" => [1, 2, 3]}})
    assert res_save = json_response(conn_save, 200)
    assert res_save["success"] == true
    assert res_save["stream_id"] == "test_cam"

    conn_invalid = post(conn, ~p"/api/zone/test_cam", %{"config" => "invalid-json{"})
    assert json_response(conn_invalid, 400)["success"] == false
  end

  test "POST /api/alert handles non-list detections safely", %{conn: conn} do
    conn_nil = post(conn, ~p"/api/alert", %{"stream_id" => "test_cam", "detections" => nil})
    assert json_response(conn_nil, 200)["status"] == "ok"

    conn_map = post(conn, ~p"/api/alert", %{"stream_id" => "test_cam", "detections" => %{"foo" => "bar"}})
    assert json_response(conn_map, 200)["status"] == "ok"
  end

  test "Settings.set_gateway_url handles empty and nil cleanly" do
    Settings.set_gateway_url("")
    assert Settings.get_gateway_url() == nil

    Settings.set_gateway_url(nil)
    assert Settings.get_gateway_url() == nil

    Settings.set_gateway_url("http://192.168.1.100:8181/")
    assert Settings.get_gateway_url() == "http://192.168.1.100:8181/"
  end

  test "Streams.replace_all_streams properly sets enabled: false with atom keys" do
    Streams.replace_all_streams([
      %{
        stream_id: "disabled_cam",
        rtsp_url: "rtsp://192.168.1.1:8554/live",
        enabled: false
      }
    ])

    stream = Streams.get_stream_by_stream_id("disabled_cam")
    assert stream.enabled == false
  end

  test "Streams.replace_all_streams properly sets enabled: false with string false from HTML form" do
    Streams.replace_all_streams([
      %{
        "stream_id" => "form_disabled_cam",
        "rtsp_url" => "rtsp://192.168.1.1:8554/live",
        "enabled" => "false"
      }
    ])

    stream = Streams.get_stream_by_stream_id("form_disabled_cam")
    assert stream.enabled == false
  end

  test "POST /api/alert receives detection alert", %{conn: conn} do
    payload = %{
      "stream_id" => "test_cam",
      "detections" => [
        %{"alert_type" => "person", "label" => "person", "triggered" => true}
      ]
    }
    conn_res = post(conn, ~p"/api/alert", payload)
    assert res = json_response(conn_res, 200)
    assert res["status"] == "ok"
    assert res["alert_summary"] == "person"
  end
end
