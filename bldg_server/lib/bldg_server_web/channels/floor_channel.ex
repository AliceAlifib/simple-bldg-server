defmodule BldgServerWeb.FloorChannel do
  use Phoenix.Channel

  alias BldgServer.Buildings
  alias BldgServer.Privacy
  alias BldgServer.Residents
  alias BldgServer.Relations

  require Logger

  def join("floor:" <> flr, params, socket) do
    socket = socket |> assign(:flr, flr) |> with_view_token(params)

    # Require an authenticated principal to join (any resident, or a machine
    # principal like a battery). Dual-run: when :enforce_auth is off, anonymous
    # joins are allowed. A floor in a private bldg is for who may see it, always.
    cond do
      not sees?(socket) ->
        {:error, %{reason: "not found"}}

      socket.assigns[:current_resident] || socket.assigns[:machine_authed] || viewer(socket).view ||
          not BldgServerWeb.ResidentAuth.enforce_auth?() ->
        Logger.info("[FloorChannel] Client joined floor:#{flr}")
        Privacy.subscribe()
        {:ok, socket}

      true ->
        {:error, %{reason: "unauthorized"}}
    end
  end

  def handle_in("request_scan", _params, socket) do
    flr = socket.assigns.flr

    container_bldg_addr = Buildings.get_flr_bldg(flr)
    container = Buildings.get_bldg!(container_bldg_addr)
    seen = &Privacy.visible(&1, viewer(socket))

    push(socket, "scan_result", %{
      bldgs: [container | Buildings.list_all_bldgs_in_flr(flr)] |> seen.() |> Enum.map(&serialize_bldg/1),
      residents: Residents.list_all_residents_in_flr(flr) |> seen.() |> Enum.map(&serialize_resident_public/1),
      roads: Relations.list_all_roads_in_flr(flr) |> seen.() |> Enum.map(&serialize_road/1),
      markers: Relations.list_all_markers_in_flr(flr) |> seen.() |> Enum.map(&serialize_marker/1)
    })

    {:noreply, socket}
  end

  # A fresh view token, before the one it joined with runs out.
  def handle_in("view_token", params, socket) do
    renewed = with_view_token(socket, params)

    if viewer(renewed).view && sees?(renewed),
      do: {:reply, :ok, renewed},
      else: {:reply, {:error, %{reason: "not found"}}, socket}
  end

  # A view token ran out (an older one's timer finds a newer deadline), or a bldg was made private under us.
  def handle_info({:view_token_over, until}, socket) do
    if socket.assigns[:view_until] == until, do: {:stop, {:shutdown, :closed}, socket}, else: {:noreply, socket}
  end

  def handle_info(:privacy_changed, socket) do
    if sees?(socket), do: {:noreply, socket}, else: {:stop, {:shutdown, :closed}, socket}
  end

  defp viewer(socket), do: socket.assigns[:viewer] || Privacy.nobody()

  # A view token opens its own bldg's floors and no other's.
  defp sees?(%{assigns: %{flr: flr}} = socket) do
    case viewer(socket) do
      %{view: nil} = viewer -> not Privacy.closed?([flr], viewer)
      %{view: id} = viewer -> Privacy.opens?(id, flr) and not Privacy.closed?([flr], viewer)
    end
  end

  defp with_view_token(socket, params) do
    case Privacy.read_view_token(params["token"]) do
      {id, left} ->
        until = System.monotonic_time(:millisecond) + left * 1000
        Process.send_after(self(), {:view_token_over, until}, left * 1000)
        socket |> assign(:viewer, %{viewer(socket) | view: id}) |> assign(:view_until, until)

      nil ->
        socket
    end
  end

  # Serialization helpers -- same shape as the view render functions

  def serialize_bldg(bldg) do
    %{
      id: bldg.id,
      bldg_url: bldg.bldg_url,
      address: bldg.address,
      name: bldg.name,
      flr: bldg.flr,
      flr_url: bldg.flr_url,
      flr_level: bldg.flr_level,
      nesting_depth: bldg.nesting_depth,
      x: bldg.x,
      y: bldg.y,
      width: bldg.width,
      height: bldg.height,
      is_composite: bldg.is_composite,
      web_url: bldg.web_url,
      entity_type: bldg.entity_type,
      state: bldg.state,
      category: bldg.category,
      tags: bldg.tags,
      summary: bldg.summary,
      picture_url: bldg.picture_url,
      color: bldg.color,
      size: bldg.size,
      variant: bldg.variant,
      owners: bldg.owners,
      previous_messages: bldg.previous_messages,
      updated_at: bldg.updated_at,
      data: bldg.data,
      visual_language:
        if(bldg.visual_language, do: Jason.encode!(bldg.visual_language), else: nil),
      # Keep parity with BldgView.render("bldg.json"): a channel scan must carry
      # favorite_view_points too, or clients hydrating from the channel lose them.
      favorite_view_points: bldg.favorite_view_points || []
    }
  end

  # Public resident shape broadcast over the floor channel to every joiner.
  # DELIBERATELY omits `email` and `session_id`: the channel is world-readable
  # (any socket can join a floor), and session_id is a credential used by the
  # verification_status flow — neither may leak to other clients. Full detail
  # (incl. email) is served only to the resident themselves via the
  # authenticated REST endpoint.
  def serialize_resident_public(resident) do
    %{
      id: resident.id,
      alias: resident.alias,
      name: resident.name,
      home_bldg: resident.home_bldg,
      is_online: resident.is_online,
      location: resident.location,
      flr: resident.flr,
      flr_url: resident.flr_url,
      x: resident.x,
      y: resident.y,
      direction: resident.direction,
      previous_messages: resident.previous_messages,
      other_attributes: resident.other_attributes,
      nesting_depth: resident.nesting_depth,
      last_login_at: resident.last_login_at,
      updated_at: resident.updated_at,
      view_mode: resident.view_mode
    }
  end

  def serialize_road(road) do
    %{
      id: road.id,
      flr: road.flr,
      from_address: road.from_address,
      to_address: road.to_address,
      from_x: road.from_x,
      from_y: road.from_y,
      to_x: road.to_x,
      to_y: road.to_y,
      owners: road.owners,
      color: road.color,
      road_class: road.road_class,
      curve: road.curve
    }
  end

  # Same shape as MarkerView.render("marker.json").
  def serialize_marker(marker) do
    %{
      id: marker.id,
      flr: marker.flr,
      name: marker.name,
      marker_type: marker.marker_type,
      xs: marker.xs,
      ys: marker.ys,
      color: marker.color,
      marker_class: marker.marker_class,
      owners: marker.owners,
      data: marker.data
    }
  end
end
