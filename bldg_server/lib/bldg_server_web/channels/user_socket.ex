defmodule BldgServerWeb.UserSocket do
  use Phoenix.Socket

  require Logger
  alias BldgServer.{Batteries, Privacy}
  alias BldgServerWeb.ResidentAuth

  ## Channels
  channel "floor:*", BldgServerWeb.FloorChannel

  # Authenticate the socket from a `token` connect param (same bearer token as
  # the REST API). The resident is assigned for channel authorization. Dual-run:
  # when :enforce_auth is off, an anonymous socket is still accepted (logged);
  # once enforced, a missing/invalid token denies the connection.
  def connect(params, socket, _connect_info) do
    token = Map.get(params, "token")
    resident = ResidentAuth.resident_from_token(token)
    service = ResidentAuth.service_token?(token)
    battery = Batteries.authenticate_battery_key(token)
    # who this is to a private bldg (BldgServer.Privacy)
    socket = assign(socket, :viewer, Privacy.viewer(resident: resident, service: service, battery: battery))

    cond do
      resident ->
        {:ok, socket |> assign(:current_resident, resident) |> assign(:machine_authed, false)}

      # Machine principals (a battery — e.g. file-system-battery's floor-channel
      # transport — or the trusted service) authenticate with their key as the
      # `token` param.
      service || battery ->
        {:ok, socket |> assign(:current_resident, nil) |> assign(:machine_authed, true)}

      # Will show a view token when it joins a floor: there, and not here, because what is in the connect
      # params is in the address of the request and so in logs. Until then it is nobody and joins nothing.
      params["view"] == "1" ->
        {:ok, socket |> assign(:current_resident, nil) |> assign(:machine_authed, false)}

      ResidentAuth.enforce_auth?() ->
        :error

      true ->
        Logger.warning("[auth] anonymous socket connect (dual-run: allowed)")
        {:ok, socket |> assign(:current_resident, nil) |> assign(:machine_authed, false)}
    end
  end

  # Identify sockets by resident so a revoked session can be force-disconnected:
  #     BldgServerWeb.Endpoint.broadcast("resident_socket:#{id}", "disconnect", %{})
  # Anonymous (dual-run) sockets return nil.
  def id(%{assigns: %{current_resident: %{id: rid}}}), do: "resident_socket:#{rid}"
  def id(_socket), do: nil
end
