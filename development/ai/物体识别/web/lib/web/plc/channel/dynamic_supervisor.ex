defmodule Web.Plc.Channel.DynamicSupervisor do
  @moduledoc false

  use DynamicSupervisor

  def start_link(init_arg) do
    DynamicSupervisor.start_link(__MODULE__, init_arg, name: __MODULE__)
  end

  @impl true
  def init(_init_arg) do
    DynamicSupervisor.init(strategy: :one_for_one)
  end

  def start_channel(stream_id, plc_config) do
    DynamicSupervisor.start_child(
      __MODULE__,
      {Web.Plc.Channel.WorkerSupervisor, %{stream_id: stream_id, plc_config: plc_config}}
    )
  end

  def stop_channel(pid) when is_pid(pid) do
    case DynamicSupervisor.terminate_child(__MODULE__, pid) do
      :ok -> :ok
      {:error, :not_found} -> :ok
    end
  end
end
