defmodule BldgServerWeb.PrivateBldgsTest do
  @moduledoc "A private bldg does not exist for anybody but who may see it, with `:enforce_auth` off as on."
  use BldgServerWeb.ConnCase
  import Phoenix.ChannelTest, only: [assert_push: 2, assert_reply: 2, refute_reply: 3]

  alias BldgServer.{Batteries, Buildings, Privacy, Relations, Repo}
  alias BldgServerWeb.{Endpoint, FloorChannel, UserSocket}

  @flr "g/b(2,1)/l0"

  setup %{conn: conn} do
    prev = Application.get_env(:bldg_server, :enforce_auth)
    key_before = Application.get_env(:bldg_server, :service_api_key)
    Application.put_env(:bldg_server, :enforce_auth, false)
    Application.put_env(:bldg_server, :service_api_key, "the-service-key")

    on_exit(fn ->
      Application.put_env(:bldg_server, :enforce_auth, prev)
      Application.put_env(:bldg_server, :service_api_key, key_before)
    end)

    seed_ground_floor()
    acme = org("acme", 2)
    zeta = org("zeta", 20)
    open = bldg(%{address: "g/b(40,1)", bldg_url: "g/open", x: 40, name: "open"})
    {:ok, key, _} = Batteries.provision_battery_credential("aic", "aic@example.com")
    # the same type and owner: anybody can have such a key while registration is open
    {:ok, twin_key, _} = Batteries.provision_battery_credential("aic", "aic@example.com")
    conn = put_req_header(conn, "accept", "application/json")

    for b <- [acme, zeta], do: assert(conn |> auth(key) |> post(path(b.address, "/private")) |> json_response(200))
    {:ok, conn: conn, key: key, twin_key: twin_key, acme: acme, zeta: zeta, open: open}
  end

  defp org(name, x) do
    b = bldg(%{address: "g/b(#{x},1)", bldg_url: "g/#{name}", web_url: "w/#{name}", x: x, name: name, is_composite: true, entity_type: "team"})
    flr = b.address <> "/l0"
    inside = bldg(%{address: "#{flr}/b(3,4)", bldg_url: "g/#{name}/l0/secret", web_url: "w/#{name}/secret", flr: flr, flr_url: "g/#{name}/l0", x: 3, y: 4, name: "secret"})
    road = road(%{flr: flr, from_address: inside.address, to_address: inside.address})
    marker = marker(%{flr: flr, name: "area"})
    resident = resident(%{flr: flr, location: "#{flr}/b(1,1)"})
    Map.merge(Map.take(b, [:id, :address, :bldg_url]), %{flr: flr, inside: inside, road: road, marker: marker, resident: resident})
  end

  defp auth(conn, token), do: put_req_header(conn, "authorization", "Bearer " <> token)
  defp enc(s), do: URI.encode(s, &URI.char_unreserved?/1)
  defp path(address, more \\ ""), do: "/v1/bldgs/#{enc(address)}#{more}"
  defp pass(conn, key, org), do: (conn |> auth(key) |> post(path(org.address, "/view_token")) |> json_response(200))["token"]
  defp status(conn, method, path, body \\ nil), do: conn |> dispatch(Endpoint, method, path, body) |> Map.fetch!(:status)

  defp tried(fun) do
    fun.()
  rescue
    e in Ecto.NoResultsError -> Plug.Exception.status(e)
  end

  defp reads(o) do
    [
      path(o.address), path(o.inside.address), path(enc(o.inside.address)),
      "/v1/bldgs/by_bldg_url?bldg_url=#{enc(o.bldg_url)}", "/v1/bldgs/by_bldg_url?bldg_url=#{enc(o.inside.bldg_url)}",
      "/v1/bldgs/resolve_address?web_url=#{enc(o.inside.web_url)}",
      "/v1/bldgs/look/#{enc(o.flr)}", "/v1/bldgs/scan/#{enc(o.flr)}", "/v1/bldgs/scan/#{enc(enc(o.flr))}",
      "/v1/roads/#{o.road.id}", "/v1/markers/#{o.marker.id}", "/v1/residents/#{o.resident.id}"
    ]
  end

  defp lists(o) do
    for what <- ~w(roads markers residents), how <- ~w(look scan), do: "/v1/#{what}/#{how}/#{enc(o.flr)}"
  end

  defp count(conn, path) do
    case conn |> get(path) |> json_response(200) do
      %{"data" => list} -> length(list)
      list -> length(list)
    end
  end

  describe "reading" do
    test "nobody, a stranger's battery and another org's pass find nothing; the battery and the org's pass find it",
         %{conn: conn, key: key, twin_key: twin_key, acme: acme, zeta: zeta} do
      outsiders = [conn, auth(conn, twin_key), auth(conn, "nonsense"), auth(conn, pass(conn, key, zeta))]
      insiders = [auth(conn, key), auth(conn, pass(conn, key, acme)), auth(conn, "the-service-key")]

      for p <- reads(acme) do
        for c <- outsiders, do: assert({p, 404} == {p, tried(fn -> status(c, :get, p) end)})
        for c <- insiders, do: assert({p, 200} == {p, tried(fn -> status(c, :get, p) end)})
      end

      for p <- lists(acme) do
        for c <- outsiders, do: assert({p, 0} == {p, count(c, p)})
        for c <- insiders, do: assert({p, 1} == {p, count(c, p)})
      end
    end

    test "the ground lists no private org, and still lists what is open", %{conn: conn, key: key, acme: acme} do
      for p <- ["/v1/bldgs/scan/g", "/v1/bldgs/scan/#{enc(acme.address)}", "/v1/bldgs/look/g", "/v1/bldgs", "/v1/roads", "/v1/roads/scan/g", "/v1/markers", "/v1/markers/scan/g", "/v1/residents", "/v1/residents/scan/g"] do
        body = get(conn, p).resp_body
        refute body =~ "acme", p
        refute body =~ "g/b(2,1)", p
        refute body =~ "secret", p
      end

      assert get(conn, "/v1/bldgs/scan/g").resp_body =~ "g/open"
      assert get(auth(conn, key), "/v1/bldgs/scan/g").resp_body =~ "acme"
      # a pass is for its own org and nothing around it
      mine = get(auth(conn, pass(conn, key, acme)), "/v1/bldgs").resp_body
      assert mine =~ "acme"
      refute mine =~ "zeta"
      refute mine =~ "g/open"
    end

    test "a bldg whose address only begins the same is not private", %{conn: conn} do
      near = bldg(%{address: "g/b(2,10)", bldg_url: "g/acme2", x: 2, y: 10, name: "acme2"})
      assert status(conn, :get, path(near.address)) == 200
    end

    test "a signed-in owner of the private bldg sees it; an owner of the ground around it does not", %{conn: conn, acme: acme} do
      Buildings.get_bldg!(acme.address) |> Ecto.Changeset.change(owners: ["Owner@example.com"]) |> Repo.update!()
      Buildings.get_bldg!("g") |> Ecto.Changeset.change(owners: ["ground@example.com"]) |> Repo.update!()

      for {email, want} <- [{"owner@example.com", 200}, {"ground@example.com", 404}] do
        r = resident(%{email: email})
        s = session(%{resident_id: r.id, email: email})
        token = BldgServer.Token.generate_auth_token(r.id, s.session_id)
        assert tried(fn -> status(auth(conn, token), :get, path(acme.inside.address)) end) == want
      end
    end

    test "a pass is good with enforcement on, runs out, and dies when the bldg is opened", %{conn: conn, key: key, acme: acme} do
      token = pass(conn, key, acme)
      Application.put_env(:bldg_server, :enforce_auth, true)
      assert status(auth(conn, token), :get, "/v1/bldgs/scan/#{enc(acme.flr)}") == 200
      assert status(conn, :get, "/v1/bldgs/scan/#{enc(acme.flr)}") == 401

      old = Phoenix.Token.sign(Endpoint, "bldg view token", {acme.id, 0}, signed_at: System.system_time(:second) - Privacy.view_token_seconds() - 5)
      assert status(auth(conn, old), :get, "/v1/bldgs/scan/#{enc(acme.flr)}") == 401
    end
  end

  describe "writing" do
    defp writes(o) do
      entity = %{"flr" => o.flr, "flr_url" => "g/acme/l0", "name" => "x", "entity_type" => "task"}
      say = %{"action_type" => "SAY", "resident_email" => "a@example.com", "bldg_url" => "g/open", "say_flr" => "g", "say_flr_url" => "g", "say_location" => "g/b(1,1)", "say_speaker" => "a", "say_mimetype" => "text/plain", "say_recipient" => "", "say_text" => "hi"}

      [
        {:post, "/v1/bldgs/build", %{"entity" => entity}},
        {:post, "/v1/bldgs", %{"bldg" => %{"bldg_url" => "g/acme/l0/fake", "address" => "g/b(60,60)", "flr" => "g"}}},
        {:patch, path(o.inside.address), %{"bldg" => %{"summary" => "mine"}}},
        {:patch, path(enc(o.inside.address)), %{"bldg" => %{"summary" => "mine"}}},
        {:patch, "/v1/bldgs/g", %{"bldg" => %{"address" => "h"}}},
        {:patch, path("g/b(40,1)"), %{"bldg" => %{"address" => o.flr <> "/b(9,9)"}}},
        {:post, path(o.inside.address, "/relocate_to/#{enc("g/b(70,70)")}"), %{}},
        {:post, path(enc(o.inside.address), "/favorite_view_points"), %{"view_point" => %{"name" => "v"}}},
        {:delete, path(o.address), nil},
        {:delete, "/v1/bldgs/g", nil},
        {:post, "/v1/bldgs/delete_in_flr", %{"flr" => o.address}},
        {:post, "/v1/bldgs/delete_in_flr", %{"flr" => "g"}},
        {:post, "/v1/roads/delete_in_flr", %{"flr" => o.flr}},
        {:post, "/v1/markers/delete_in_flr", %{"flr" => "g"}},
        {:post, "/v1/roads", %{"road" => %{"flr" => o.flr, "from_address" => "a", "to_address" => "b"}}},
        {:post, "/v1/markers", %{"marker" => %{"flr" => o.flr, "name" => "m"}}},
        {:patch, "/v1/roads/#{o.road.id}", %{"road" => %{"color" => "red"}}},
        {:delete, "/v1/roads/#{o.road.id}", nil},
        {:patch, "/v1/markers/#{o.marker.id}", %{"marker" => %{"color" => "red"}}},
        {:delete, "/v1/markers/#{o.marker.id}", nil},
        {:post, "/v1/batteries/attach", %{"battery" => %{"bldg_url" => "g/acme/l0/spy", "flr" => "g/acme/l0", "callback_url" => "http://localhost/x"}}},
        {:post, "/v1/batteries/act", %{say | "bldg_url" => "g/acme"}},
        {:post, "/v1/batteries/act", %{say | "say_flr_url" => "g/acme/l0"}},
        {:post, "/v1/batteries/act", %{say | "say_text" => "/relocate bldg g/acme/l0/secret here"}},
        {:post, "/v1/residents/act", %{say | "say_text" => "/edit acme/l0/secret summary mine"}},
        {:post, "/v1/residents/act", %{say | "say_text" => "/delete bldg acme"}},
        {:post, "/v1/residents/act", %{"action_type" => "ENTER_BLDG", "resident_email" => "a@example.com", "bldg_address" => o.address, "bldg_url" => "g/acme"}},
        {:delete, path(o.address, "/private"), nil},
        {:post, path(o.address, "/view_token"), %{}}
      ]
    end

    test "nobody, a stranger's battery and even the org's own pass change nothing", %{conn: conn, key: key, twin_key: twin_key, acme: acme} do
      before = {Buildings.get_bldg!(acme.address), Buildings.get_bldg!(acme.inside.address), Relations.get_road!(acme.road.id), Relations.get_marker!(acme.marker.id), length(Buildings.list_bldgs())}

      for {method, p, body} <- writes(acme), {who, c} <- [nobody: conn, stranger: auth(conn, twin_key), pass: auth(conn, pass(conn, key, acme))] do
        got = tried(fn -> status(c, method, p, body) end)
        assert got in [401, 403, 404], "#{who} #{method} #{p} #{inspect(body)} → #{got}"
      end

      assert before == {Buildings.get_bldg!(acme.address), Buildings.get_bldg!(acme.inside.address), Relations.get_road!(acme.road.id), Relations.get_marker!(acme.marker.id), length(Buildings.list_bldgs())}
    end

    test "the battery builds, changes and deletes inside as before", %{conn: conn, key: key, acme: acme} do
      c = auth(conn, key)
      made = c |> post("/v1/bldgs/build", %{"entity" => %{"flr" => acme.flr, "flr_url" => "g/acme/l0", "name" => "x", "entity_type" => "task"}}) |> json_response(201)
      assert status(c, :patch, path(made["data"]["address"]), %{"bldg" => %{"summary" => "s"}}) == 200
      assert status(c, :delete, path(made["data"]["address"])) == 204
      assert status(c, :post, "/v1/markers/delete_in_flr", %{"flr" => acme.flr}) == 200
      assert status(c, :post, "/v1/bldgs/delete_in_flr", %{"flr" => acme.address}) == 200
      assert Buildings.get_bldg!(acme.address).private
    end

    test "what is open can be changed as before", %{conn: conn, open: open} do
      assert status(conn, :patch, path(open.address), %{"bldg" => %{"summary" => "s"}}) == 200
      assert status(conn, :patch, path(open.address), %{"bldg" => %{"private" => true}}) == 200
      refute Buildings.get_bldg!(open.address).private
      assert status(conn, :delete, path(open.address)) == 204
    end

    test "only a battery or the service makes private; the service gives a bldg to a new key", %{conn: conn, key: key, twin_key: twin_key, acme: acme, open: open} do
      assert status(conn, :post, path(open.address, "/private"), %{}) == 401
      assert status(auth(conn, key), :post, path(acme.address, "/private"), %{"battery_key" => twin_key}) == 403
      assert status(auth(conn, "the-service-key"), :post, path(acme.address, "/private"), %{"battery_key" => twin_key}) == 200
      assert status(auth(conn, twin_key), :get, path(acme.inside.address)) == 200
      assert tried(fn -> status(auth(conn, key), :get, path(acme.inside.address)) end) == 404
    end
  end

  describe "the ground" do
    test "is closed by nobody", %{conn: conn, key: key} do
      for who <- [key, "the-service-key"], do: assert(conn |> auth(who) |> status(:post, path("g", "/private")) == 403)
      assert conn |> status(:get, path("g")) == 200
    end
  end

  describe "live changes" do
    test "are told inside the private bldg and not around it", %{acme: acme} do
      Endpoint.subscribe("floor:g")
      Endpoint.subscribe("floor:#{acme.flr}")
      {:ok, _} = Buildings.update_bldg(acme.inside, %{"summary" => "new"})
      assert_receive %{topic: "floor:" <> @flr, event: "bldg_updated"}
      {:ok, _} = Relations.update_marker(acme.marker, %{"color" => "red"})
      assert_receive %{topic: "floor:" <> @flr, event: "marker_updated"}
      {:ok, _} = Buildings.update_bldg(Buildings.get_bldg!(acme.address), %{"summary" => "new"})
      {:ok, _} = Buildings.delete_bldg(acme.inside)
      assert_receive %{topic: "floor:" <> @flr, event: "bldg_deleted"}
      refute_receive %{topic: "floor:g"}, 50
    end

    test "leave no note on the ground", %{acme: acme} do
      {:ok, _} = Buildings.update_bldg(acme.inside, %{"summary" => "new"})
      refute inspect(Buildings.get_bldg!("g").previous_messages) =~ "acme"
      refute inspect(Buildings.get_bldg!("g").previous_messages) =~ "b(2,1)"
      assert Buildings.get_bldg!(acme.address).previous_messages != nil
    end

    test "from before it was private are taken off the bldgs around it, and no others are", %{conn: conn, key: key} do
      new = bldg(%{address: "g/b(60,1)", bldg_url: "g/newco", x: 60, name: "newco", is_composite: true, entity_type: "team"})
      say = &Jason.encode!(%{"say_text" => "/notify bldg_created done: #{&1}|"})
      others = [say.("g/newco2|g/b(60,10)"), say.("g/other|g/b(6,1)"), say.("g/xg/newco-old|g/b(160,1)")]
      mine = [say.("g/newco|g/b(9,9)"), say.("g/x|g/b(60,1)"), say.("g/newco/l0/deal|g/b(60,1)/l0/b(1,1)")]
      ground = Buildings.get_bldg!("g") |> Ecto.Changeset.change(previous_messages: mine ++ others) |> Repo.update!()
      assert conn |> auth(key) |> post(path(new.address, "/private")) |> json_response(200)
      assert Buildings.get_bldg!(ground.address).previous_messages == others
    end

    test "are not left by building through the API and closing at once", %{conn: conn, key: key} do
      entity = %{"flr" => "g", "flr_url" => "g", "name" => "nextco", "entity_type" => "team"}
      made = conn |> auth(key) |> post("/v1/bldgs/build", %{"entity" => entity}) |> json_response(201)
      assert inspect(Buildings.get_bldg!("g").previous_messages) =~ "nextco"
      assert conn |> auth(key) |> post(path(made["data"]["address"], "/private")) |> json_response(200)
      refute conn |> get("/v1/bldgs/scan/g") |> response(200) =~ "nextco"
    end

    defp joined(params, topic, connect \\ %{}) do
      {:ok, socket} = Phoenix.ChannelTest.__connect__(Endpoint, UserSocket, connect, [])
      Phoenix.ChannelTest.subscribe_and_join(socket, FloorChannel, topic, params)
    end

    test "a private floor is joined with its own pass or the battery's key", %{conn: conn, key: key, twin_key: twin_key, acme: acme, zeta: zeta} do
      topic = "floor:#{acme.flr}"
      assert {:error, %{reason: "not found"}} = joined(%{}, topic)
      assert {:error, _} = joined(%{}, topic, %{"token" => twin_key})
      assert {:error, _} = joined(%{"token" => pass(conn, key, zeta)}, topic)
      assert {:error, _} = joined(%{"token" => pass(conn, key, acme)}, "floor:g")
      assert {:ok, _, _} = joined(%{}, topic, %{"token" => key})
      assert {:ok, _, socket} = joined(%{"token" => pass(conn, key, acme)}, topic)

      ref = Phoenix.ChannelTest.push(socket, "request_scan", %{})
      assert_push "scan_result", %{bldgs: bldgs, roads: [_], markers: [_]}
      assert length(bldgs) == 2
      refute_reply ref, :error, 10

      Application.put_env(:bldg_server, :enforce_auth, true)
      assert {:ok, _, _} = joined(%{"token" => pass(conn, key, acme)}, topic, %{"view" => "1"})
      assert {:error, _} = joined(%{}, "floor:g", %{"view" => "1"})
    end

    test "a scan of the ground over the channel leaves the private out" do
      {:ok, _, socket} = joined(%{}, "floor:g")
      Phoenix.ChannelTest.push(socket, "request_scan", %{})
      assert_push "scan_result", payload
      refute inspect(payload) =~ "acme"
      refute inspect(payload) =~ "b(2,1)"
    end

    test "a pass that runs out ends the channel, unless a fresh one came", %{conn: conn, key: key, acme: acme} do
      Process.flag(:trap_exit, true)
      {:ok, _, socket} = joined(%{"token" => pass(conn, key, acme)}, "floor:#{acme.flr}")
      first = :sys.get_state(socket.channel_pid).assigns.view_until
      Process.sleep(2)
      ref = Phoenix.ChannelTest.push(socket, "view_token", %{"token" => pass(conn, key, acme)})
      assert_reply ref, :ok
      send(socket.channel_pid, {:view_token_over, first})
      ref = Phoenix.ChannelTest.push(socket, "view_token", %{"token" => "nonsense"})
      # a bad one changes nothing: the pass it holds is still good
      assert_reply ref, :ok
      second = :sys.get_state(socket.channel_pid).assigns.view_until
      assert second > first
      pid = socket.channel_pid
      send(pid, {:view_token_over, second})
      assert_receive {:EXIT, ^pid, {:shutdown, :closed}}
    end

    test "who watches a bldg that is made private, and may not, is dropped", %{conn: conn, key: key, open: open} do
      Process.flag(:trap_exit, true)
      {:ok, _, socket} = joined(%{}, "floor:#{open.address}/l0")
      {:ok, _, ground} = joined(%{}, "floor:g")
      assert status(auth(conn, key), :post, path(open.address, "/private"), %{}) == 200
      pid = socket.channel_pid
      assert_receive {:EXIT, ^pid, {:shutdown, :closed}}
      assert Process.alive?(ground.channel_pid)
    end
  end
end
