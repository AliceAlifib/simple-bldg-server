defmodule BldgServerWeb.PrivacyController do
  @moduledoc "Closing a bldg to all but who may see it, and passes to look inside (`BldgServer.Privacy`)."
  use BldgServerWeb, :controller

  alias BldgServer.{Batteries, Buildings, Privacy}
  alias BldgServerWeb.{PrivateAccess, ResidentAuth}

  action_fallback(BldgServerWeb.FallbackController)

  plug(:require_machine)

  @doc """
  The bldg and all inside it are private to the calling battery from now on; again is no change. The service may
  name another battery by its key (`battery_key`), which is how a battery that lost its key gets its bldgs back.
  """
  def make_private(conn, %{"address" => address} = params) do
    bldg = PrivateAccess.see!(conn, Buildings.get_bldg!(address))

    with :ok <- not_the_ground(bldg),
         {:ok, credential_id} <- credential_id(conn, params),
         {:ok, _} <- Privacy.make_private(bldg, credential_id) do
      json(conn, %{address: bldg.address, private: true})
    end
  end

  def make_public(conn, %{"address" => address}) do
    bldg = PrivateAccess.see!(conn, Buildings.get_bldg!(address))
    with {:ok, _} <- Privacy.make_public(bldg), do: json(conn, %{address: bldg.address, private: false})
  end

  @doc "A view token for a private bldg: read-only, for this bldg alone, for `seconds`."
  def view_token(conn, %{"address" => address}) do
    bldg = PrivateAccess.see!(conn, Buildings.get_bldg!(address))

    if bldg.private,
      do: json(conn, %{token: Privacy.view_token(bldg), seconds: Privacy.view_token_seconds()}),
      else: {:error, :not_found}
  end

  # The ground is everyone's: closing it would close every bldg there is.
  defp not_the_ground(%{address: address}),
    do: if(String.contains?(address, "/"), do: :ok, else: {:error, :forbidden})

  defp credential_id(conn, %{"battery_key" => key}) do
    credential = if ResidentAuth.service?(conn), do: Batteries.authenticate_battery_key(key)
    if credential, do: {:ok, credential.id}, else: {:error, :forbidden}
  end

  defp credential_id(conn, _params), do: {:ok, with(%{id: id} <- conn.assigns[:current_battery], do: id)}

  defp require_machine(conn, _opts) do
    if ResidentAuth.machine?(conn),
      do: conn,
      else: conn |> put_status(:unauthorized) |> json(%{error: "a battery's key is required"}) |> halt()
  end
end
