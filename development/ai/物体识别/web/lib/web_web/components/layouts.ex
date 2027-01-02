defmodule WebWeb.Layouts do
  @moduledoc """
  This module holds layouts and related functionality
  used by your application.
  """
  use WebWeb, :html

  embed_templates "layouts/*"

  @doc """
  Renders your app layout.

  This function is typically invoked from every template,
  and it often contains your application menu, sidebar,
  or similar.

  ## Examples

      <Layouts.app flash={@flash}>
        <h1>Content</h1>
      </Layouts.app>

  """
  attr :flash, :map, required: true, doc: "the map of flash messages"

  attr :current_scope, :map,
    default: nil,
    doc: "the current [scope](https://hexdocs.pm/phoenix/scopes.html)"

  slot :inner_block, required: true

  def app(assigns) do
    ~H"""
    <main>
      <.flash_group flash={@flash} />
      {render_slot(@inner_block)}
    </main>
    """
  end

  @doc """
  Unified top navigation bar shared by all LiveView pages.
  """
  attr :page_title, :string, required: true
  attr :active_tab, :atom, required: true
  attr :ui_locked, :boolean, default: false

  def topbar(assigns) do
    ~H"""
    <header class="sticky top-0 z-40 mb-4 pt-3 pb-2 bg-zinc-100/95 backdrop-blur-sm">
      <div class="bg-white rounded-xl border border-zinc-200 shadow-sm p-3.5 flex flex-wrap items-center justify-between gap-3">
        <div class="flex items-center gap-2.5">
          <div class="w-2.5 h-2.5 rounded-full bg-blue-600 animate-pulse"></div>
          <h1 class="text-base sm:text-lg font-bold text-zinc-800 tracking-tight">{@page_title}</h1>
        </div>

        <div class="flex items-center gap-2">
          <nav
            id="live-session-nav"
            class="flex items-center gap-1.5 bg-zinc-100 p-1 rounded-lg border border-zinc-200 text-xs"
          >
            <.link navigate={~p"/"} id="nav-monitor" class={nav_item_class(@active_tab == :monitor)}>
              监控
            </.link>
            <%= unless @ui_locked do %>
              <.link navigate={~p"/config"} id="nav-config" class={nav_item_class(@active_tab == :config)}>
                配置
              </.link>
              <.link navigate={~p"/calibrate"} id="nav-calibrate" class={nav_item_class(@active_tab == :calibrate)}>
                标定
              </.link>
            <% end %>
          </nav>

          <button
            type="button"
            id="btn-toggle-lock"
            phx-click="toggle_lock"
            class={"px-2.5 py-1.5 rounded-lg border text-xs font-semibold cursor-pointer transition-colors whitespace-nowrap " <>
              if(@ui_locked, do: "border-amber-300 bg-amber-50 text-amber-800", else: "border-zinc-200 bg-white text-zinc-600 hover:bg-zinc-50")}
          >
            {if @ui_locked, do: "已锁定 · 解锁", else: "运行锁定"}
          </button>
        </div>
      </div>
    </header>
    """
  end

  defp nav_item_class(true),
    do: "px-3.5 py-1.5 rounded-md font-bold text-white bg-zinc-800 shadow-xs transition-all whitespace-nowrap"

  defp nav_item_class(false),
    do: "px-3.5 py-1.5 rounded-md font-semibold text-zinc-600 hover:text-zinc-900 hover:bg-white/80 transition-all whitespace-nowrap"

  @doc """
  Shows the flash group with standard titles and content.

  ## Examples

      <.flash_group flash={@flash} />
  """
  attr :flash, :map, required: true, doc: "the map of flash messages"
  attr :id, :string, default: "flash-group", doc: "the optional id of flash container"

  def flash_group(assigns) do
    ~H"""
    <div id={@id} aria-live="polite">
      <.flash kind={:info} flash={@flash} />
      <.flash kind={:error} flash={@flash} />

      <.flash
        id="client-error"
        kind={:error}
        title={gettext("We can't find the internet")}
        phx-disconnected={show(".phx-client-error #client-error") |> JS.remove_attribute("hidden")}
        phx-connected={hide("#client-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        {gettext("Attempting to reconnect")}
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>

      <.flash
        id="server-error"
        kind={:error}
        title={gettext("Something went wrong!")}
        phx-disconnected={show(".phx-server-error #server-error") |> JS.remove_attribute("hidden")}
        phx-connected={hide("#server-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        {gettext("Attempting to reconnect")}
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>
    </div>
    """
  end

  @doc """
  Provides dark vs light theme toggle based on themes defined in app.css.

  See <head> in root.html.heex which applies the theme before page load.
  """
  def theme_toggle(assigns) do
    ~H"""
    <div class="card relative flex flex-row items-center border-2 border-base-300 bg-base-300 rounded-full">
      <div class="absolute w-1/3 h-full rounded-full border-1 border-base-200 bg-base-100 brightness-200 left-0 [[data-theme=light]_&]:left-1/3 [[data-theme=dark]_&]:left-2/3 transition-[left]" />

      <button
        class="flex p-2 cursor-pointer w-1/3"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="system"
      >
        <.icon name="hero-computer-desktop-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>

      <button
        class="flex p-2 cursor-pointer w-1/3"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="light"
      >
        <.icon name="hero-sun-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>

      <button
        class="flex p-2 cursor-pointer w-1/3"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="dark"
      >
        <.icon name="hero-moon-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>
    </div>
    """
  end

  attr :embedded, :boolean, default: false
  attr :flash, :map, required: true
  attr :page_title, :string, default: ""
  attr :active_tab, :atom, required: true
  attr :ui_locked, :boolean, default: false
  slot :inner_block, required: true

  def page_shell(assigns) do
    ~H"""
    <%= if @embedded do %>
      <div>
        {render_slot(@inner_block)}
      </div>
    <% else %>
      <Layouts.app flash={@flash}>
        <div class="w-full min-h-screen px-4 sm:px-6 lg:px-8 pb-6 bg-zinc-100">
          <Layouts.topbar page_title={@page_title} active_tab={@active_tab} ui_locked={@ui_locked} />
          {render_slot(@inner_block)}
        </div>
      </Layouts.app>
    <% end %>
    """
  end
end
