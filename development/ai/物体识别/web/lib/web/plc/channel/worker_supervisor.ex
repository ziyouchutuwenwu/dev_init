defmodule Web.Plc.Channel.WorkerSupervisor do
  use Supervisor, restart: :transient

  def start_link(%{stream_id: stream_id} = opts) do
    Supervisor.start_link(__MODULE__, opts, name: registry_name(stream_id))
  end

  def get_supervisor_pid(stream_id) do
    Web.Plc.Channel.Registry.lookup_pid({:supervisor, stream_id})
  end

  defp registry_name(stream_id) do
    Web.Plc.Channel.Registry.via({:supervisor, stream_id})
  end

  @impl true
  def init(opts) do
    children = [
      {Web.Plc.Channel.Worker, opts}
    ]

    Supervisor.init(children, strategy: :one_for_one, max_restarts: 10_000, max_seconds: 5)
  end
end
