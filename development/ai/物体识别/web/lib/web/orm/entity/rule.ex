defmodule Web.Orm.Entity.Rule do
  use Ecto.Schema
  import Ecto.Changeset

  @valid_else_modes ~w(on_event on_timeout)

  schema "rules" do
    field :name, :string
    field :stream_id, :string
    field :enabled, :boolean, default: true
    field :priority, :integer, default: 100
    field :cooldown_sec, :integer, default: 1
    field :condition, :string, default: "{}"
    field :then_actions, :string, default: "[]"
    field :else_actions, :string, default: "[]"
    field :else_mode, :string, default: "on_event"
    field :timeout_reset_sec, :integer, default: 0
    field :last_triggered_at, :utc_datetime

    timestamps(type: :utc_datetime)
  end

  def valid_else_modes, do: @valid_else_modes

  def changeset(rule, attrs) do
    rule
    |> cast(attrs, [
      :name,
      :stream_id,
      :enabled,
      :priority,
      :cooldown_sec,
      :condition,
      :then_actions,
      :else_actions,
      :else_mode,
      :timeout_reset_sec,
      :last_triggered_at
    ])
    |> validate_required([:name, :stream_id])
    |> validate_number(:cooldown_sec, greater_than_or_equal_to: 0)
    |> validate_number(:timeout_reset_sec, greater_than_or_equal_to: 0)
    |> validate_number(:priority, greater_than_or_equal_to: 0)
    |> validate_inclusion(:else_mode, @valid_else_modes)
  end
end
