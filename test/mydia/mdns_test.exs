defmodule Mydia.MdnsTest do
  use ExUnit.Case, async: false

  alias Mydia.Mdns

  import MdnsLite.DNS

  defp config(env), do: Mdns.from_env!(&Map.get(env, &1))

  test "advertises mydia.local by default, including empty environment settings" do
    assert config(%{}) == %Mdns{enabled: true, hostname: "mydia.local"}
    assert config(%{"MDNS_HOSTNAME" => "", "MDNS_ENABLED" => ""}) == config(%{})
  end

  test "normalizes bare labels and .local hostnames" do
    for name <- ["Media-Room", "media-room.local", " MEDIA-ROOM.LOCAL "] do
      assert config(%{"MDNS_HOSTNAME" => name}).hostname == "media-room.local"
    end

    assert config(%{"MDNS_HOSTNAME" => "x"}).hostname == "x.local"
    label = String.duplicate("a", 63)
    assert config(%{"MDNS_HOSTNAME" => label}).hostname == label <> ".local"
  end

  test "rejects invalid names and overlong DNS labels" do
    for name <- [
          " ",
          ".local",
          "a.b.local",
          "mydia.local.local",
          "media.example.com",
          "-media",
          "media-",
          "media_room",
          "http://media.local",
          "media:4000",
          String.duplicate("a", 64)
        ] do
      assert_raise ArgumentError, ~r/MDNS_HOSTNAME/, fn ->
        config(%{"MDNS_HOSTNAME" => name})
      end
    end
  end

  test "supports an explicit disable switch and rejects typos" do
    for value <- ["false", "0"], do: refute(config(%{"MDNS_ENABLED" => value}).enabled)
    for value <- ["true", "1"], do: assert(config(%{"MDNS_ENABLED" => value}).enabled)

    assert_raise ArgumentError, ~r/MDNS_ENABLED/, fn ->
      config(%{"MDNS_ENABLED" => "flase"})
    end
  end

  test "default origins accept the advertised hostname only when enabled" do
    assert Mdns.check_origin(nil, "example.com", config(%{})) ==
             ["//example.com", "//mydia.local"]

    custom = config(%{"MDNS_HOSTNAME" => "media"})
    assert Mdns.check_origin(nil, "media.local", custom) == ["//media.local"]
    assert Mdns.check_origin(nil, "example.com", %{custom | enabled: false}) == ["//example.com"]
  end

  test "explicit origin restrictions are preserved" do
    assert Mdns.check_origin("false", "example.com", config(%{})) == false

    assert Mdns.check_origin(
             "https://example.com,http://media.local:4000",
             "example.com",
             config(%{})
           ) ==
             ["https://example.com", "http://media.local:4000"]
  end

  describe "responder lifecycle" do
    setup do
      for {app, key} <- [
            {:mydia, Mdns},
            {:mydia, MydiaWeb.Endpoint},
            {:mdns_lite, :hosts},
            {:mdns_lite, :excluded_ifnames}
          ] do
        previous = Application.fetch_env(app, key)
        on_exit(fn -> restore_env(app, key, previous) end)
      end

      previous_cli = System.get_env("MYDIA_CLI_MODE")
      System.delete_env("MYDIA_CLI_MODE")

      on_exit(fn ->
        if previous_cli,
          do: System.put_env("MYDIA_CLI_MODE", previous_cli),
          else: System.delete_env("MYDIA_CLI_MODE")
      end)

      Application.put_env(:mydia, Mdns, config(%{}))
      endpoint = Application.get_env(:mydia, MydiaWeb.Endpoint, [])
      Application.put_env(:mydia, MydiaWeb.Endpoint, Keyword.put(endpoint, :server, true))

      # Exercise the real responder's record table without claiming a LAN name.
      {:ok, interfaces} = :inet.getifaddrs()

      Application.put_env(
        :mdns_lite,
        :excluded_ifnames,
        Enum.map(interfaces, fn {name, _} -> to_string(name) end)
      )

      :ok
    end

    test "disabled mDNS starts no responder" do
      Application.put_env(:mydia, Mdns, %Mdns{enabled: false})
      assert Mdns.start_link([]) == :ignore
      refute Process.whereis(MdnsLite.Supervisor)
    end

    test "maintenance commands with no web server start no responder" do
      Application.put_env(:mydia, MydiaWeb.Endpoint, server: false)
      assert Mdns.start_link([]) == :ignore
      refute Process.whereis(MdnsLite.Supervisor)
    end

    test "CLI mode starts no responder even if PHX_SERVER is set" do
      System.put_env("MYDIA_CLI_MODE", "true")
      assert Mdns.start_link([]) == :ignore
      refute Process.whereis(MdnsLite.Supervisor)
    end

    test "serving the endpoint starts hostname answers for the configured name" do
      for hostname <- ["mydia.local", "media-room.local"] do
        Application.put_env(:mydia, Mdns, %Mdns{hostname: hostname})
        start_supervised!(Mdns)
        assert Process.whereis(MdnsLite.Supervisor)

        query = dns_query(class: :in, type: :a, domain: String.to_charlist(hostname))

        result =
          MdnsLite.TableServer.query(query, %MdnsLite.IfInfo{ipv4_address: {192, 168, 1, 42}})

        assert [answer] = result.answer
        assert dns_rr(answer, :data) == {192, 168, 1, 42}
        assert dns_rr(answer, :domain) == String.to_charlist(hostname)

        unrelated = dns_query(class: :in, type: :a, domain: ~c"other.local")
        assert MdnsLite.TableServer.query(unrelated, %MdnsLite.IfInfo{}).answer == []

        stop_supervised!(Mdns)
        refute Process.whereis(MdnsLite.Supervisor)
      end
    end
  end

  defp restore_env(app, key, {:ok, value}), do: Application.put_env(app, key, value)
  defp restore_env(app, key, :error), do: Application.delete_env(app, key)
end
