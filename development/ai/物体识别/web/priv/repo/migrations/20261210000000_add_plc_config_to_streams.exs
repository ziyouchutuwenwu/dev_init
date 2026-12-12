defmodule Web.Repo.Migrations.AddPlcConfigToStreams do
  use Ecto.Migration

  def change do
    alter table(:streams) do
      add :plc_config, :text
    end
  end
end
