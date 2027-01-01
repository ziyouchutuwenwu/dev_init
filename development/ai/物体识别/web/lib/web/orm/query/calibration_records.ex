defmodule Web.Orm.Query.CalibrationRecords do
  import Ecto.Query

  alias Web.Orm.Entity.CalibrationRecord
  alias Web.Repo

  def get_by_index(index) when is_integer(index) do
    Repo.get_by(CalibrationRecord, template_index: index)
  end

  def get_by_index(_), do: nil

  def upsert(attrs) when is_map(attrs) do
    idx = Map.get(attrs, :template_index) || Map.get(attrs, "template_index")

    case get_by_index(idx) do
      nil ->
        %CalibrationRecord{}
        |> CalibrationRecord.changeset(attrs)
        |> Repo.insert()

      existing ->
        existing
        |> CalibrationRecord.changeset(attrs)
        |> Repo.update()
    end
  end

  def delete_by_index(index) when is_integer(index) do
    Repo.transaction(fn ->
      from(r in CalibrationRecord, where: r.template_index == ^index)
      |> Repo.delete_all()

      # 与 detector 内存模板向量下标保持一致：删除后将更大的 index 减 1
      from(r in CalibrationRecord,
        where: r.template_index > ^index,
        order_by: [asc: r.template_index]
      )
      |> Repo.all()
      |> Enum.each(fn rec ->
        rec
        |> CalibrationRecord.changeset(%{template_index: rec.template_index - 1})
        |> Repo.update()
      end)
    end)
  end

  def delete_by_index(_), do: {:ok, :noop}

  def clear_all do
    Repo.delete_all(CalibrationRecord)
  end

  def decode_json(nil), do: nil
  def decode_json(""), do: nil

  def decode_json(str) when is_binary(str) do
    case Jason.decode(str) do
      {:ok, val} -> val
      _ -> nil
    end
  end
end
