defmodule Web.Repo.Migrations.CreatePlcDevices do
  use Ecto.Migration

  def change do
    create table(:plc_devices) do
      add :plc_id, :string, null: false
      add :name, :string, null: false, default: ""
      add :protocol, :string, null: false, default: "s7"
      add :conn_config, :text, null: false, default: "{}"
      add :enabled, :boolean, null: false, default: true

      timestamps(type: :utc_datetime)
    end

    create unique_index(:plc_devices, [:plc_id])
  end
end
