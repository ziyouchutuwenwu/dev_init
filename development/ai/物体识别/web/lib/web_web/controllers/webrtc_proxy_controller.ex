defmodule WebWeb.WebrtcProxyController do
  @moduledoc """
  Proxies WebRTC SDP signaling POST requests from the browser (`/api/webrtc/:stream_id`)
  to the configured Rust gateway (`:gateway_url`), so the browser never connects
  directly to `:8181` or depends on a hardcoded LAN IP.
  """
  use WebWeb, :controller

  def offer(conn, %{"stream_id" => stream_id}) do
    {:ok, sdp, conn} = Plug.Conn.read_body(conn)
    base_url = Web.ModelLoader.resolve_gateway_url() |> String.trim_trailing("/")
    upstream = "#{base_url}/api/webrtc/#{stream_id}"

    content_type =
      case Plug.Conn.get_req_header(conn, "content-type") do
        [ct | _] when ct != "" -> ct
        _ -> "text/plain"
      end

    case Req.post(upstream,
           body: sdp,
           headers: [{"content-type", content_type}],
           receive_timeout: 5_000,
           retry: false
         ) do
      {:ok, %Req.Response{status: status, body: body, headers: headers}} ->
        resp_ct =
          case Map.get(headers, "content-type") do
            [ct | _] when is_binary(ct) -> ct
            ct when is_binary(ct) -> ct
            _ -> "application/sdp"
          end

        conn
        |> put_resp_content_type(resp_ct)
        |> send_resp(status, to_string(body))

      {:error, reason} ->
        conn
        |> put_status(:bad_gateway)
        |> json(%{error: "webrtc proxy failed", reason: inspect(reason)})
    end
  end
end
