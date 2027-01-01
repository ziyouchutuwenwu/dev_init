defmodule Web.Orm.Query.Settings do
  import Ecto.Query, warn: false
  alias Web.Repo
  alias Web.Orm.Entity.Setting

  def get_setting(key, default \\ nil) do
    case Repo.get_by(Setting, key: key) do
      nil -> default
      %Setting{value: nil} -> default
      %Setting{value: ""} -> default
      %Setting{value: value} -> value
    end
  end

  def set_setting(key, value) do
    case Repo.get_by(Setting, key: key) do
      nil ->
        %Setting{}
        |> Setting.changeset(%{key: key, value: to_string(value)})
        |> Repo.insert()

      setting ->
        setting
        |> Setting.changeset(%{value: to_string(value)})
        |> Repo.update()
    end
  end

  def get_gateway_url do
    case get_setting("gateway_url") do
      url when is_binary(url) and url != "" -> url
      _ -> Application.get_env(:web, :gateway_url, "")
    end
  end

  def set_gateway_url(url) when is_binary(url) do
    set_setting("gateway_url", String.trim(url))
  end

  def set_gateway_url(nil) do
    set_setting("gateway_url", "")
  end

  def get_alert_callback_url do
    get_setting("alert_callback_url", "")
  end

  def set_alert_callback_url(url) when is_binary(url) do
    trimmed = String.trim(url)
    set_setting("alert_callback_url", trimmed)
  end

  def set_alert_callback_url(nil) do
    set_setting("alert_callback_url", "")
  end

  def get_alert_timeout_sec do
    get_setting("alert_timeout_sec", "3")
  end

  def set_alert_timeout_sec(sec) do
    val = to_string(sec || "3") |> String.trim()
    set_setting("alert_timeout_sec", if(val == "", do: "3", else: val))
  end

  def get_selected_classes do
    case get_setting("selected_classes") do
      nil ->
        Web.ModelLoader.default_classes_for_model(Web.ModelLoader.first_model_id())

      str when is_binary(str) ->
        case Jason.decode(str) do
          {:ok, list} when is_list(list) -> list
          _ -> Web.ModelLoader.default_classes_for_model(Web.ModelLoader.first_model_id())
        end
    end
  end

  def set_selected_classes(classes) when is_list(classes) do
    set_setting("selected_classes", Jason.encode!(classes))
  end

  def ui_locked? do
    get_setting("ui_locked", "false") in ["true", "1", true]
  end

  def set_ui_locked(locked) when is_boolean(locked) do
    set_setting("ui_locked", to_string(locked))
  end
end
