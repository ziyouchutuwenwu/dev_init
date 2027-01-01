defmodule Web.Orm.Entity.PlcDevice do
  use Ecto.Schema
  import Ecto.Changeset

  @valid_protocols ~w(s7 modbus_tcp modbus_rtu fins ethernet_ip)

  schema "plc_operations" do
    field :operation_id, :string
    field :name, :string, default: ""
    field :protocol, :string, default: "s7"
    field :conn_config, :string, default: "{}"
    field :enabled, :boolean, default: true
    field :min_interval_ms, :integer, default: 500

    timestamps(type: :utc_datetime)
  end

  def valid_protocols, do: @valid_protocols

  def changeset(device, attrs) do
    device
    |> cast(attrs, [:operation_id, :name, :protocol, :conn_config, :enabled, :min_interval_ms])
    |> validate_required([:operation_id, :protocol])
    |> validate_format(:operation_id, ~r/^[a-zA-Z0-9_\-]+$/, message: "只允许字母、数字、下划线和短横线")
    |> validate_inclusion(:protocol, @valid_protocols, message: "不支持的 PLC 协议")
    |> validate_number(:min_interval_ms, greater_than_or_equal_to: 0)
    |> unique_constraint(:operation_id)
  end
end
