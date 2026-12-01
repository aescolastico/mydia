defmodule Mydia.Downloads.Usenet.SettingsTest do
  use Mydia.DataCase, async: false
  alias Mydia.Config.Schema.{BuiltInUsenet, UsenetProvider, Paths}
  alias Mydia.Downloads.Usenet.Settings

  test "Usenet is explicitly disabled by default and accepts multiple priority providers" do
    refute %BuiltInUsenet{}.enabled

    cs =
      BuiltInUsenet.changeset(%BuiltInUsenet{}, %{
        "providers" => [
          %{"id" => "primary", "host" => "news.example.com", "priority" => 0},
          %{"id" => "fallback", "host" => "backup.example.com", "priority" => 10}
        ]
      })

    assert cs.valid?
    assert length(Ecto.Changeset.get_field(cs, :providers)) == 2
  end

  test "provider overlay JSON becomes validated embedded structs without reflecting invalid secrets" do
    json =
      Jason.encode!([
        %{id: "primary", host: "news.example.com", username: "user", password: "never-reflect"}
      ])

    assert {:ok, [:built_in_usenet, :providers], providers} =
             Paths.cast_overlay("built_in_usenet.providers", json)

    cs = BuiltInUsenet.changeset(%BuiltInUsenet{}, %{providers: providers})
    assert cs.valid?
    [provider] = Ecto.Changeset.get_field(cs, :providers)
    assert %UsenetProvider{password: "never-reflect"} = provider
    refute inspect(provider) =~ "never-reflect"
    assert {:error, error} = Paths.cast_overlay("built_in_usenet.providers", "never-reflect")
    refute error =~ "never-reflect"
  end

  test "blank passwords preserve saved credentials by stable provider ID" do
    current = %BuiltInUsenet{
      providers: [
        %UsenetProvider{id: "p", host: "news.example.com", username: "user", password: "saved"}
      ]
    }

    cs =
      Settings.changeset(
        %{
          "providers" => [
            %{"id" => "p", "host" => "backup.example.com", "username" => "user", "password" => ""}
          ]
        },
        current
      )

    assert cs.valid?

    assert [%UsenetProvider{host: "backup.example.com", password: "saved"}] =
             Ecto.Changeset.get_field(cs, :providers)
  end

  test "provider configuration cannot enable an empty client or accept unsafe resource values" do
    refute BuiltInUsenet.changeset(%BuiltInUsenet{}, %{enabled: true}).valid?

    refute BuiltInUsenet.changeset(%BuiltInUsenet{}, %{
             concurrent_downloads: 0,
             download_path: "/"
           }).valid?

    refute UsenetProvider.changeset(%UsenetProvider{}, %{id: "x", host: "https://user:pass@host"}).valid?
  end

  test "environment managed fields cannot be overwritten by form submission" do
    System.put_env("MYDIA_USENET_CONCURRENT_DOWNLOADS", "7")
    on_exit(fn -> System.delete_env("MYDIA_USENET_CONCURRENT_DOWNLOADS") end)

    cs =
      Settings.changeset(%{"concurrent_downloads" => "1"}, %BuiltInUsenet{concurrent_downloads: 7})

    assert Ecto.Changeset.get_field(cs, :concurrent_downloads) == 7
  end

  test "client setup cannot relocate internal engine state or change its API binding" do
    current = %BuiltInUsenet{state_path: "/config/existing-usenet", api_port: 9091}
    cs = Settings.changeset(%{"state_path" => "/other", "api_port" => "9999"}, current)
    assert Ecto.Changeset.get_field(cs, :state_path) == current.state_path
    assert Ecto.Changeset.get_field(cs, :api_port) == current.api_port
    refute :state_path in Settings.fields()
    refute :api_port in Settings.fields()
  end
end
