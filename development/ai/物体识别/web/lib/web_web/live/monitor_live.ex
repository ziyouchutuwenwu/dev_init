defmodule WebWeb.MonitorLive do
  use WebWeb, :live_view

  alias Web.Orm.Query.Settings
  alias Web.Orm.Query.Streams

  @impl true
  def mount(_params, _session, socket) do
    socket =
      socket
      |> assign(:page_title, "监控")
      |> assign(:active_tab, :monitor)
      |> assign(:ui_locked, Settings.ui_locked?())
      |> assign(:gateway_url, Settings.get_gateway_url() || "")
      |> assign(:selected_classes, Settings.get_selected_classes() || [])
      |> assign(:stream_list, Streams.list_streams())
      |> assign(:connected_streams, MapSet.new())

    {:ok, socket}
  end

  @impl true
  def handle_event("toggle_lock", _params, socket) do
    new_locked = !socket.assigns.ui_locked
    Settings.set_ui_locked(new_locked)
    {:noreply, assign(socket, :ui_locked, new_locked)}
  end

  @impl true
  def handle_event("stream_connected_state", %{"stream_id" => stream_id, "connected" => true}, socket) do
    {:noreply, assign(socket, :connected_streams, MapSet.put(socket.assigns.connected_streams, stream_id))}
  end

  def handle_event("stream_connected_state", %{"stream_id" => stream_id, "connected" => false}, socket) do
    {:noreply, assign(socket, :connected_streams, MapSet.delete(socket.assigns.connected_streams, stream_id))}
  end

  @impl true
  def handle_info(_msg, socket), do: {:noreply, socket}
end
