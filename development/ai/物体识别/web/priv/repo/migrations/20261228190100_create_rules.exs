defmodule Web.Repo.Migrations.CreateRules do
  use Ecto.Migration

  def change do
    create table(:rules) do
      add :name, :string, null: false
      add :stream_id, :string, null: false
      add :enabled, :boolean, null: false, default: true
      add :priority, :integer, null: false, default: 100
      add :cooldown_sec, :integer, null: false, default: 1
      add :condition, :text, null: false, default: "{}"
      add :then_actions, :text, null: false, default: "[]"
      add :else_actions, :text, null: false, default: "[]"
      add :else_mode, :string, null: false, default: "on_event"
      add :timeout_reset_sec, :integer, null: false, default: 0
      add :last_triggered_at, :utc_datetime

      timestamps(type: :utc_datetime)
    end

    create index(:rules, [:stream_id])
    create index(:rules, [:enabled])
  end
end
