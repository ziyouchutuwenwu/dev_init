defmodule WebWeb.ConnCase do
  use ExUnit.CaseTemplate

  using do
    quote do
      @endpoint WebWeb.Endpoint

      use WebWeb, :verified_routes

      import Plug.Conn
      import Phoenix.ConnTest
      import Phoenix.LiveViewTest
      import WebWeb.ConnCase
    end
  end

  setup tags do
    Web.DataCase.setup_sandbox(tags)
    {:ok, conn: Phoenix.ConnTest.build_conn()}
  end
end

defmodule Web.DataCase do
  use ExUnit.CaseTemplate

  using do
    quote do
      alias Web.Repo

      import Ecto
      import Ecto.Changeset
      import Ecto.Query
      import Web.DataCase
    end
  end

  setup tags do
    Web.DataCase.setup_sandbox(tags)
    :ok
  end

  def setup_sandbox(tags) do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Web.Repo, shared: not tags[:async])
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
  end
end
