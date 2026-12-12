defmodule Web.Plc.Channel.Registry do

  def child_spec(_opts) do
    Registry.child_spec(keys: :unique, name: __MODULE__)
  end

  def via(key) do
    {:via, Registry, {__MODULE__, key}}
  end

  def lookup_pid(key) do
    case Registry.lookup(__MODULE__, key) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end

  def running_supervisor_ids do
    Registry.select(__MODULE__, [{{{:supervisor, :"$1"}, :_, :_}, [], [:"$1"]}])
  end
end
