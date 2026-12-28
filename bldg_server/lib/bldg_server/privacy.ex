defmodule BldgServer.Privacy do
  @moduledoc """
  Private bldgs. A private bldg, and everything inside it, exists only for who may see it:

  - the battery that made it private (by its credential's id: anybody can provision a key with the same
    type and owner email while `:enforce_auth` is off, so those two prove nothing)
  - the trusted service
  - a signed-in resident who is among the bldg's own `owners`
  - a **view token**: signed here, for one private bldg, read-only, good for `view_token_seconds/0`. The
    battery hands these to people it has signed in itself.

  This holds whether or not `:enforce_auth` is on, so one tenant can be closed on a server whose other
  clients still send no credentials. To everyone else a private bldg is not found, and the events of what
  is inside it are not sent to the floors around it.
  """

  import Ecto.Query, only: [from: 2]

  alias BldgServer.Batteries.{Battery, BatteryCredential}
  alias BldgServer.Buildings.Bldg
  alias BldgServer.Relations.{Marker, Road}
  alias BldgServer.Repo
  alias BldgServer.Residents.Resident

  @topic "privacy"
  @view_salt "bldg view token"
  @view_token_seconds 15 * 60

  @typedoc "Who is asking. `view` is the id of the one bldg a view token is for."
  @type viewer :: %{service: boolean, credential_id: integer | nil, email: String.t() | nil, view: integer | nil}

  @nobody %{service: false, credential_id: nil, email: nil, view: nil}
  def nobody, do: @nobody

  @doc "Every private bldg: only what the checks need."
  def roots do
    Repo.all(
      from(b in Bldg,
        where: b.private,
        select: map(b, [:id, :address, :bldg_url, :owners, :private_credential_id])
      )
    )
  end

  # ------------------------------------------------------------------ who may

  @doc "Whether `viewer` may see what is inside the private bldg `root`."
  def may?(viewer, root) do
    viewer.service or viewer.view == root.id or
      (viewer.credential_id != nil and viewer.credential_id == root.private_credential_id) or
      owner?(viewer.email, root.owners)
  end

  defp owner?(email, owners) do
    mine = normal(email)
    mine != "" and Enum.any?(owners || [], &(normal(&1) == mine))
  end

  defp normal(nil), do: ""
  defp normal(email), do: email |> String.trim() |> String.downcase()

  @doc "The private bldgs that are closed to `viewer`."
  def closed_to(viewer), do: Enum.reject(roots(), &may?(viewer, &1))

  @doc "The records (bldgs, roads, markers, residents, batteries) that `viewer` may see."
  def visible(records, viewer), do: visible(records, viewer, closed_to(viewer))

  def visible(records, %{view: view} = viewer, closed) when view != nil do
    # a view token is a pass to one bldg: it opens nothing else, public or not
    case Enum.find(roots(), &(&1.id == view)) do
      nil -> []
      root -> records |> Enum.filter(&inside_any?(&1, [root])) |> visible(%{viewer | view: nil}, closed)
    end
  end

  def visible(records, _viewer, []), do: records
  def visible(records, _viewer, closed), do: Enum.reject(records, &inside_any?(&1, closed))

  @doc "Whether any of these addresses or bldg_urls is a private bldg closed to `viewer`, or inside one."
  def closed?(paths, viewer) do
    closed = closed_to(viewer)
    Enum.any?(paths, &path_inside_any?(&1, closed))
  end

  @doc "Whether something under `path` (or `path` itself) is closed to `viewer`: deleting or moving it would reach in."
  def holds_closed?(path, viewer) do
    Enum.any?(closed_to(viewer), &(within?(&1.address, path) or within?(&1.bldg_url, path)))
  end

  @doc "Whether the private bldg `id` is the one `path` is in: what a view token for it opens."
  def opens?(id, path), do: Enum.any?(roots(), &(&1.id == id and path_inside_any?(path, [&1])))

  # ------------------------------------------------------------------ where things are

  @doc "Whether `path` is `root` or somewhere under it. Whole segments: `g/b(1,2)` does not hold `g/b(1,2)0`."
  def within?(path, root) when is_binary(path) and is_binary(root),
    do: path == root or String.starts_with?(path, root <> "/")

  def within?(_, _), do: false

  defp path_inside_any?(path, roots), do: Enum.any?(roots, &(within?(path, &1.address) or within?(path, &1.bldg_url)))
  defp inside_any?(record, roots), do: Enum.any?(places(record), &path_inside_any?(&1, roots))

  defp places(%Bldg{} = b), do: [b.address, b.bldg_url, b.flr, b.flr_url]
  defp places(%Road{} = r), do: [r.flr, r.from_address, r.to_address]
  defp places(%Marker{} = m), do: [m.flr]
  defp places(%Resident{} = r), do: [r.flr, r.flr_url, r.location]
  defp places(%Battery{} = b), do: [b.bldg_url, b.flr]

  @doc """
  The floors, of `floors`, that may be told about a change at `path`: none that is outside a private bldg
  the change is inside of.
  """
  def floors_told(floors, path) do
    around = Enum.filter(roots(), &(within?(path, &1.address) or within?(path, &1.bldg_url)))
    Enum.filter(floors, fn flr -> Enum.all?(around, &within?(flr, &1.address)) end)
  end

  # ------------------------------------------------------------------ making private

  @doc """
  Makes a bldg private to a battery's credential (nil: to the service and the bldg's owners alone). Whoever
  is watching it and may not is dropped, and the notes the bldgs around it kept of it from before are taken out.
  """
  def make_private(%Bldg{} = bldg, credential_id) do
    Repo.transaction(fn ->
      case bldg |> Ecto.Changeset.change(private: true, private_credential_id: credential_id) |> Repo.update() do
        {:ok, private} -> forget_around(private) && private
        {:error, changeset} -> Repo.rollback(changeset)
      end
    end)
    |> tap(&with {:ok, _} <- &1, do: Phoenix.PubSub.broadcast(BldgServer.PubSub, @topic, :privacy_changed))
  end

  # "bldg_created done: g/acme|g/b(2,1)" on the ground names the bldg to everybody.
  defp forget_around(%Bldg{address: address, bldg_url: url}) do
    names = Regex.compile!("(^|[^\\w/])(" <> Enum.map_join([address, url], "|", &Regex.escape/1) <> ")(?![\\w-])")

    for b <- Repo.all(from(b in Bldg, where: b.address in ^around(address), lock: "FOR UPDATE")),
        kept = Enum.reject(b.previous_messages || [], &(&1 =~ names)),
        kept != (b.previous_messages || []),
        do: b |> Ecto.Changeset.change(previous_messages: kept) |> Repo.update!()

    true
  end

  # every address this one is under: "g/b(1,1)/l0/b(2,2)" → "g", "g/b(1,1)", ... (that a floor is no bldg does no harm)
  defp around(address) do
    parts = String.split(address, "/")
    for n <- 1..(length(parts) - 1)//1, do: parts |> Enum.take(n) |> Enum.join("/")
  end

  def make_public(%Bldg{} = bldg),
    do: bldg |> Ecto.Changeset.change(private: false, private_credential_id: nil) |> Repo.update()

  @doc "The calling process gets `:privacy_changed` when a bldg is made private."
  def subscribe, do: Phoenix.PubSub.subscribe(BldgServer.PubSub, @topic)

  # ------------------------------------------------------------------ view tokens

  def view_token_seconds, do: @view_token_seconds

  def view_token(%Bldg{private: true, id: id}) do
    until = System.system_time(:second) + @view_token_seconds
    Phoenix.Token.sign(BldgServerWeb.Endpoint, @view_salt, {id, until})
  end

  @doc "`{bldg id, seconds left}` for a good view token, else nil."
  def read_view_token(token) when is_binary(token) do
    case Phoenix.Token.verify(BldgServerWeb.Endpoint, @view_salt, token, max_age: @view_token_seconds) do
      {:ok, {id, until}} -> {id, max(until - System.system_time(:second), 0)}
      _ -> nil
    end
  end

  def read_view_token(_), do: nil

  @doc "The viewer a principal is, for sockets and requests alike."
  def viewer(opts) do
    credential_id =
      case opts[:battery] do
        %BatteryCredential{id: id} -> id
        _ -> nil
      end

    email =
      case opts[:resident] do
        %Resident{email: email} -> email
        _ -> nil
      end

    %{@nobody | service: opts[:service] == true, credential_id: credential_id, email: email, view: opts[:view]}
  end
end
