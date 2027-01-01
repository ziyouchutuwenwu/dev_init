defmodule Web.PlcSupervisorTest do
  use ExUnit.Case, async: false

  setup do
    on_exit(fn ->
      Web.Plc.stop_channel("test_plc_1")
      Web.Plc.stop_channel("test_plc_2")
    end)

    :ok
  end

  test "keeps worker alive on expected connect error without tripping supervisor" do
    stream = %{
      stream_id: "test_plc_1",
      enabled: true,
      plc_config: %{
        "enabled" => true,
        "protocol" => "s7",
        "ip" => ""
      }
    }

    assert {:ok, sup_pid} = Web.Plc.start_channel(stream)
    assert Process.alive?(sup_pid)

    assert worker_pid = Web.Plc.Channel.Worker.get_worker_pid("test_plc_1")
    assert Process.alive?(worker_pid)

    # Give handle_continue(:connect) time to run and return {:error, :invalid_ip}
    Process.sleep(50)
    assert Process.alive?(worker_pid)
    assert Process.alive?(sup_pid)
    assert :ok == Web.Plc.notify_async(stream)
  end

  test "circuit-breaks a repeatedly crashing channel without affecting other channels" do
    stream1 = %{
      stream_id: "test_plc_1",
      enabled: true,
      plc_config: %{"enabled" => true, "protocol" => "s7", "ip" => ""}
    }

    stream2 = %{
      stream_id: "test_plc_2",
      enabled: true,
      plc_config: %{"enabled" => true, "protocol" => "s7", "ip" => ""}
    }

    assert {:ok, sup1} = Web.Plc.start_channel(stream1)
    assert {:ok, sup2} = Web.Plc.start_channel(stream2)
    assert worker2_before = Web.Plc.Channel.Worker.get_worker_pid("test_plc_2")

    sup1_ref = Process.monitor(sup1)

    # Crash channel 1's worker repeatedly (> max_restarts: 3 in 5s)
    for _ <- 1..4 do
      case Web.Plc.Channel.Worker.get_worker_pid("test_plc_1") do
        pid when is_pid(pid) ->
          Process.exit(pid, :kill)
          Process.sleep(30)

        nil ->
          :ok
      end
    end

    assert_receive {:DOWN, ^sup1_ref, :process, ^sup1, :shutdown}, 1000
    Process.sleep(50)

    # Channel 1 stays stopped (not restarted by DynamicSupervisor due to :transient)
    assert nil == Web.Plc.Channel.WorkerSupervisor.get_supervisor_pid("test_plc_1")

    # Channel 2 is completely untouched
    assert Process.alive?(sup2)
    assert worker2_before == Web.Plc.Channel.Worker.get_worker_pid("test_plc_2")
    assert Process.alive?(worker2_before)
  end
end
