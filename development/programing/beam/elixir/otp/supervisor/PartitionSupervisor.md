# PartitionSupervisor

## 说明

就是并发的 supervisor

把 PartitionSupervisor 下的子进程，绑定到多个分区上，分区可以设置为任意数

平时和普通 supervisor 没有区别，在大规模的雪崩启停的时候，恢复速度倍增，避免调用方大面积超时，缩小级联崩溃范围

## 例子

### 直接绑 worker

DemoSup -> PartitionSupervisor -> LogWorker

```elixir
defmodule DemoSup do
  use Supervisor

  def start_link(opts \\ []) do
    Supervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    children = [
      {
        PartitionSupervisor,
        child_spec: LogWorker,
        name: DemoLogPool,
        partitions: System.schedulers_online(),

        # 默认实现
        # with_arguments: fn args, _partition -> args end
        with_arguments: fn _args, partition ->
          [partition]
        end
      }
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end
end

defmodule LogWorker do
  use GenServer
  require Logger

  def start_link(partition) do
    GenServer.start_link(__MODULE__, partition)
  end

  @impl true
  def init(partition) do
    Logger.debug("LogWorker init #{inspect(partition)}")
    {:ok, partition}
  end

  @impl true
  def handle_cast({:process_log, device_id, msg}, partition) do
    Logger.debug("[分片 #{partition}] 处理设备 #{device_id} 的消息: #{msg}")
    {:noreply, partition}
  end
end

defmodule LogSender do
  def log(device_id, message) do
    target = {:via, PartitionSupervisor, {DemoLogPool, device_id}}
    GenServer.cast(target, {:process_log, device_id, message})
  end
end

defmodule Demo do
  def demo do
    DemoSup.start_link()
    # 连续发送多条不同 device_id 的消息，方便观察分片路由效果
    for id <- 1..6 do
      LogSender.log(id, "测试人造人 #{id} 号")
    end
  end
end
```

### 绑定 DynamicSupervisor

DemoSup -> PartitionedSupervisor -> SubSup -> DemoWorker

```elixir
defmodule DemoSup do
  use Supervisor

  def start_link(init_arg) do
    Supervisor.start_link(__MODULE__, init_arg, name: __MODULE__)
  end

  @impl true
  def init([init_arg1, init_arg2]) do
    children = [
      {
        PartitionSupervisor,
        # child_spec 是定义的时候, 还没有 partition
        # with_arguments 是运行的时候参数覆盖
        child_spec: {SubSup, {init_arg1, init_arg2}},
        name: DemoPartitionSup,
        with_arguments: fn [{init_arg1, init_arg2}], partition ->
          [{init_arg1, init_arg2, partition}]
        end
      }
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end
end

defmodule SubSup do
  use DynamicSupervisor
  require Logger

  def start_link({extra_arg1, extra_arg2, partition}) do
    DynamicSupervisor.start_link(__MODULE__, [extra_arg1, extra_arg2, partition])
  end

  def start_child(partition_key, child_arg1, child_arg2) do
    child_spec = %{
      id: DemoChild,
      start: {DemoChild, :start_link, [child_arg1, child_arg2]},
      shutdown: 5000,
      restart: :transient,
      type: :worker
    }

    # n 个 SubSup 创建 child, 不能固定 name, 必须通过 via 来动态寻址
    DynamicSupervisor.start_child(
      {:via, PartitionSupervisor, {DemoPartitionSup, partition_key}},
      child_spec
    )
  end

  @impl true
  def init([extra_arg1, extra_arg2, partition]) do
    Logger.info("on DynamicSupervisor init [partition: #{partition}] #{extra_arg1} #{extra_arg2}")

    DynamicSupervisor.init(
      strategy: :one_for_one,
      extra_arguments: [extra_arg1, extra_arg2]
    )
  end
end

defmodule DemoChild do
  require Logger

  def start_link(extra_arg1, extra_arg2, child_arg1, child_arg2) do
    Logger.info("on child start_link #{extra_arg1} #{extra_arg2} #{child_arg1} #{child_arg2}")
    Task.start_link(__MODULE__, :run, [])
  end

  def run() do
    Process.sleep(5 * 1000)
    Logger.info("timeout reached")
  end
end

defmodule Demo do
  require Logger

  def demo do
    Demo.start_partition_sup()
    Demo.start_workers()
    Demo.show_partitions()
  end

  def start_partition_sup do
    DemoSup.start_link([:arg1, :arg2])
  end

  def start_workers do
    keys = [:part_1, :part_2, :part_3, :part_4, :part_5, :part_6]

    Enum.map(keys, fn key ->
      SubSup.start_child(key, "child1", "child2")
    end)
  end

  def show_partitions do
    PartitionSupervisor.which_children(DemoPartitionSup)
    |> Enum.sort_by(fn {partition, _, _, _} -> partition end)
    |> Enum.each(fn {partition, pid, _type, _modules} ->
      children = DynamicSupervisor.count_children(pid)
      Logger.info("partition #{partition}: #{inspect(children)}")
    end)
  end
end
```
