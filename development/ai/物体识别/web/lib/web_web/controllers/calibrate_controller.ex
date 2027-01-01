defmodule WebWeb.CalibrateController do
  use WebWeb, :controller

  alias Web.ModelLoader

  def list(conn, params) do
    with {:ok, url} <- target_url(params, "/api/calibrate/templates"),
         {:ok, %Req.Response{status: status, body: body}} <-
           Req.get(url, connect_options: [timeout: 2000], receive_timeout: 5000, retry: false) do
      conn |> put_status(status) |> json(body)
    else
      {:error, reason} ->
        conn |> put_status(:bad_gateway) |> json(%{status: "error", message: inspect(reason)})
    end
  end

  def add(conn, params) do
    with {:ok, url} <- target_url(params, "/api/calibrate/templates"),
         {:ok, %Req.Response{status: status, body: body}} <-
           Req.post(url, json: params, connect_options: [timeout: 2000], receive_timeout: 8000, retry: false) do
      if status in 200..299 do
        refresh_models(params)
      end

      conn |> put_status(status) |> json(body)
    else
      {:error, reason} ->
        conn |> put_status(:bad_gateway) |> json(%{status: "error", message: inspect(reason)})
    end
  end

  def delete(conn, %{"index" => index} = params) do
    with {:ok, url} <- target_url(params, "/api/calibrate/templates/#{index}"),
         {:ok, %Req.Response{status: status, body: body}} <-
           Req.delete(url, connect_options: [timeout: 2000], receive_timeout: 5000, retry: false) do
      if status in 200..299 do
        refresh_models(params)
      end

      conn |> put_status(status) |> json(body)
    else
      {:error, reason} ->
        conn |> put_status(:bad_gateway) |> json(%{status: "error", message: inspect(reason)})
    end
  end

  def clear(conn, params) do
    with {:ok, url} <- target_url(params, "/api/calibrate/templates"),
         {:ok, %Req.Response{status: status, body: body}} <-
           Req.delete(url, connect_options: [timeout: 2000], receive_timeout: 5000, retry: false) do
      if status in 200..299 do
        refresh_models(params)
      end

      conn |> put_status(status) |> json(body)
    else
      {:error, reason} ->
        conn |> put_status(:bad_gateway) |> json(%{status: "error", message: inspect(reason)})
    end
  end

  def set_config(conn, params) do
    with {:ok, url} <- target_url(params, "/api/calibrate/config"),
         {:ok, %Req.Response{status: status, body: body}} <-
           Req.post(url, json: params, connect_options: [timeout: 2000], receive_timeout: 5000, retry: false) do
      conn |> put_status(status) |> json(body)
    else
      {:error, reason} ->
        conn |> put_status(:bad_gateway) |> json(%{status: "error", message: inspect(reason)})
    end
  end

  def reload(conn, params) do
    with {:ok, url} <- target_url(params, "/api/calibrate/reload"),
         {:ok, %Req.Response{status: status, body: body}} <-
           Req.post(url, json: %{}, connect_options: [timeout: 2000], receive_timeout: 5000, retry: false) do
      if status in 200..299 do
        refresh_models(params)
      end

      conn |> put_status(status) |> json(body)
    else
      {:error, reason} ->
        conn |> put_status(:bad_gateway) |> json(%{status: "error", message: inspect(reason)})
    end
  end

  defp target_url(params, path) do
    gateway_url = ModelLoader.resolve_gateway_url(params["gateway_url"])

    if gateway_url == "" do
      {:error, "未配置网关地址 (gateway_url)"}
    else
      {:ok, String.trim_trailing(gateway_url, "/") <> path}
    end
  end

  defp refresh_models(params) do
    gateway_url = ModelLoader.resolve_gateway_url(params["gateway_url"])

    if gateway_url != "" do
      ModelLoader.load_available_models_with_status(gateway_url)
    end
  end
end
