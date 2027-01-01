defmodule Web.Repo.Migrations.RenamePlcDevicesToOperations do
  use Ecto.Migration

  def change do
    drop_if_exists unique_index(:plc_devices, [:plc_id])
    rename table(:plc_devices), to: table(:plc_operations)
    rename table(:plc_operations), :plc_id, to: :operation_id
    create unique_index(:plc_operations, [:operation_id])
  end
end
