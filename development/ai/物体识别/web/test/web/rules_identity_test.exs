defmodule Web.Rules.IdentityTest do
  use WebWeb.ConnCase, async: false

  alias Web.Orm.Query.Rules
  alias Web.Orm.Query.Streams
  alias Web.Rules.Identity

  setup do
    Web.Repo.delete_all(Web.Orm.Entity.Rule)

    Streams.replace_all_streams([
      %{
        stream_id: "cam_id",
        rtsp_url: "rtsp://127.0.0.1:8554/live",
        title: "Identity Camera",
        enabled: true,
        model: "anfang",
        position: 1
      }
    ])

    :ok
  end

  test "same_target? prioritizes text, then track_id, then spatial fallback" do
    # 1. Text match overrides different track_id
    sig_a = Identity.to_signature(%{"label" => "license_plate", "track_id" => 1, "text" => "粤B12345"})
    sig_b = Identity.to_signature(%{"label" => "license_plate", "track_id" => 99, "text" => "粤B12345"})
    sig_c = Identity.to_signature(%{"label" => "license_plate", "track_id" => 1, "text" => "京A00001"})

    assert Identity.same_target?(sig_a, sig_b)
    refute Identity.same_target?(sig_a, sig_c)

    # 2. Spatial fallback catches track_id switch for stationary/slow object
    p1 = Identity.to_signature(%{"label" => "person", "track_id" => 10, "rel_box" => [0.2, 0.2, 0.4, 0.6]})
    p2 = Identity.to_signature(%{"label" => "person", "track_id" => 25, "rel_box" => [0.21, 0.21, 0.41, 0.61]})
    p3 = Identity.to_signature(%{"label" => "person", "track_id" => 26, "rel_box" => [0.7, 0.2, 0.9, 0.6]})

    assert Identity.same_target?(p1, p2)
    refute Identity.same_target?(p1, p3)
  end

  test "engine suppresses repeat trigger for same track_id/spatial target but triggers for new target" do
    Phoenix.PubSub.subscribe(Web.PubSub, "alerts")

    {:ok, rule} =
      Rules.create_rule(%{
        name: "同目标去重测试",
        stream_id: "cam_id",
        enabled: true,
        cooldown_sec: 5,
        condition: %{"op" => "all", "items" => [%{"type" => "class_present", "label" => "person"}]},
        then_actions: [%{"type" => "alert", "level" => "warning", "message" => "命中"}]
      })

    Web.Rules.Engine.reset_rule_state(rule.id)

    # Target #1 at left side -> fires
    {:ok, 1} =
      Web.Rules.Engine.evaluate_alert("cam_id", %{
        "model_id" => "anfang",
        "detections" => [%{"label" => "person", "track_id" => 1, "rel_box" => [0.1, 0.2, 0.25, 0.6]}]
      })

    assert_receive {:alert, %{alert_summary: "命中"}}, 1000

    # Same track_id #1 slightly moved -> suppressed
    {:ok, 1} =
      Web.Rules.Engine.evaluate_alert("cam_id", %{
        "model_id" => "anfang",
        "detections" => [%{"label" => "person", "track_id" => 1, "rel_box" => [0.12, 0.2, 0.27, 0.6]}]
      })

    refute_receive {:alert, %{alert_summary: "命中"}}, 200

    # Switched track_id #99 at almost exact same box -> spatial fallback suppresses
    {:ok, 1} =
      Web.Rules.Engine.evaluate_alert("cam_id", %{
        "model_id" => "anfang",
        "detections" => [%{"label" => "person", "track_id" => 99, "rel_box" => [0.11, 0.21, 0.26, 0.61]}]
      })

    refute_receive {:alert, %{alert_summary: "命中"}}, 200

    # Brand new target #2 at right side -> fires immediately!
    {:ok, 1} =
      Web.Rules.Engine.evaluate_alert("cam_id", %{
        "model_id" => "anfang",
        "detections" => [%{"label" => "person", "track_id" => 2, "rel_box" => [0.7, 0.2, 0.85, 0.6]}]
      })

    assert_receive {:alert, %{alert_summary: "命中"}}, 1000
  end
end
