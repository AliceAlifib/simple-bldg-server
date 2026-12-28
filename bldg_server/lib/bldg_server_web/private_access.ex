defmodule BldgServerWeb.PrivateAccess do
  @moduledoc """
  Private bldgs (`BldgServer.Privacy`) at the HTTP layer. Always enforced, `:enforce_auth` or not.

  Reads go by what was found: a controller passes its records through `visible/2`, or its one record through
  `see!/2`, so no spelling of an address gets round it. Writes are checked twice: `guard_private_writes/2`
  refuses a request that names something private anywhere in its parameters, and `ResidentAuth.authorize_*`
  checks the record it is about to change. What is refused is "not found", as for a bldg that is not there.
  """

  import Plug.Conn
  import Phoenix.Controller, only: [json: 2]

  alias BldgServer.Privacy
  alias BldgServerWeb.ResidentAuth

  @reads ~w(GET HEAD OPTIONS)

  @doc "Plug: assign `:view_token` (`{bldg id, seconds left}`) when the bearer token is one."
  def fetch_view_token(conn, _opts) do
    known = conn.assigns[:current_resident] || ResidentAuth.machine?(conn)

    view =
      case get_req_header(conn, "authorization") do
        ["Bearer " <> token | _] when not known -> Privacy.read_view_token(String.trim(token))
        _ -> nil
      end

    assign(conn, :view_token, view)
  end

  def viewer(conn) do
    Privacy.viewer(
      service: ResidentAuth.service?(conn),
      battery: conn.assigns[:current_battery],
      resident: conn.assigns[:current_resident],
      view: with({id, _left} <- conn.assigns[:view_token], do: id)
    )
  end

  def visible(conn, records), do: Privacy.visible(records, viewer(conn))

  @doc "The record, or the 404 a missing one gives."
  def see!(conn, record) do
    case visible(conn, [record]) do
      [record] -> record
      [] -> raise Ecto.NoResultsError, queryable: record.__struct__
    end
  end

  def sees?(conn, record), do: visible(conn, [record]) != []

  @doc """
  Plug: a write that names a private bldg, or anything inside it, in any of its parameters needs access to it.
  Deleting or moving a bldg that holds a private one does too. A view token writes nothing.
  """
  def guard_private_writes(%{method: method} = conn, _opts) when method in @reads, do: conn

  def guard_private_writes(conn, _opts) do
    who = viewer(conn)

    cond do
      who.view != nil -> refuse(conn, :forbidden, "a view token only reads")
      Privacy.closed?(paths(conn.params), who) -> refuse(conn, :not_found, "not found")
      Enum.any?(uprooted(conn), &Privacy.holds_closed?(&1, who)) -> refuse(conn, :not_found, "not found")
      true -> conn
    end
  end

  defp refuse(conn, status, error), do: conn |> put_status(status) |> json(%{error: error}) |> halt()

  # What the request deletes or moves, with everything under it.
  defp uprooted(%{method: "DELETE", params: %{"address" => address}}), do: spellings(address)
  defp uprooted(%{params: %{"address" => address, "bldg" => %{"address" => _}}}), do: spellings(address)
  defp uprooted(%{params: %{"address" => address, "new_address" => _}}), do: spellings(address)
  defp uprooted(%{path_info: path, params: %{"flr" => flr}}), do: if(List.last(path) == "delete_in_flr", do: spellings(flr), else: [])
  defp uprooted(%{params: params}), do: params |> command_targets() |> Enum.take(20)

  # Every text in the parameters that could be an address or a bldg_url. Lists are left out: they hold staged
  # items, owners and points, never an address that is acted on.
  defp paths(params) when is_map(params) do
    fields =
      Enum.flat_map(params, fn
        {_, v} when is_binary(v) -> spellings(v)
        {_, v} when is_map(v) and not is_struct(v) -> paths(v)
        _ -> []
      end)

    fields ++ command_targets(params)
  end

  # Some controllers decode a parameter once more than the router did.
  defp spellings(text) when is_binary(text) do
    [text, URI.decode(text)]
  rescue
    ArgumentError -> [text]
  end

  defp spellings(_), do: []

  # A chat command names bldgs in its words, whole (`/relocate bldg g/a here`) or from the floor it is said on
  # (`/edit a/l0/b state done`).
  defp command_targets(%{"say_text" => "/" <> _ = text} = msg) do
    words = String.split(text, " ", trim: true)
    words ++ Enum.map(words, &"#{msg["say_flr_url"]}/#{&1}")
  end

  defp command_targets(_), do: []
end
