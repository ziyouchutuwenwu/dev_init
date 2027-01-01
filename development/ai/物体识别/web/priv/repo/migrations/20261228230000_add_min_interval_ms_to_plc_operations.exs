defmodule Web.Repo.Migrations.AddMinIntervalMsToPlcOperations do
  use Ecto.Migration

  def change do
    alter table(:plc_operations) do
      add :min_interval_ms, :integer, null: false, default: 500
    end
  end
end
