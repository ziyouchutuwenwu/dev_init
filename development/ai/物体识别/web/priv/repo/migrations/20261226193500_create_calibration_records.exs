defmodule Web.Repo.Migrations.CreateCalibrationRecords do
  use Ecto.Migration

  def change do
    create table(:calibration_records) do
      add :template_index, :integer, null: false
      add :stream_id, :string
      add :label, :string, null: false
      add :threshold, :float
      add :box_json, :text
      add :rel_box_json, :text
      add :polygon_json, :text
      add :image_width, :integer
      add :image_height, :integer
      add :image_b64, :text

      timestamps(type: :utc_datetime)
    end

    create unique_index(:calibration_records, [:template_index])
  end
end
