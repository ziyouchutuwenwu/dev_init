defmodule Web.Orm.Entity.CalibrationRecord do
  use Ecto.Schema
  import Ecto.Changeset

  schema "calibration_records" do
    field :template_index, :integer
    field :stream_id, :string
    field :label, :string
    field :threshold, :float
    field :box_json, :string
    field :rel_box_json, :string
    field :polygon_json, :string
    field :image_width, :integer
    field :image_height, :integer
    field :image_b64, :string

    timestamps(type: :utc_datetime)
  end

  def changeset(record, attrs) do
    record
    |> cast(attrs, [
      :template_index,
      :stream_id,
      :label,
      :threshold,
      :box_json,
      :rel_box_json,
      :polygon_json,
      :image_width,
      :image_height,
      :image_b64
    ])
    |> validate_required([:template_index, :label])
    |> unique_constraint(:template_index)
  end
end
