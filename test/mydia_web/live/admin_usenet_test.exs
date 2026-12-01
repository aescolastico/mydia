defmodule MydiaWeb.AdminUsenetTest do
  use MydiaWeb.ConnCase, async: false
  import Phoenix.LiveViewTest

  alias Mydia.Config.Schema.{BuiltInUsenet, UsenetProvider}
  alias Mydia.Downloads.Usenet

  setup %{conn: conn} do
    previous = Application.get_env(:mydia, :runtime_config)

    environment =
      Map.new(BuiltInUsenet.env_vars(), fn {_field, key} -> {key, System.get_env(key)} end)

    Enum.each(environment, fn {key, _value} -> System.delete_env(key) end)
    Application.put_env(:mydia, :runtime_config, Mydia.Config.Schema.defaults())

    on_exit(fn ->
      Application.put_env(:mydia, :runtime_config, previous)

      Enum.each(environment, fn {key, value} ->
        if value, do: System.put_env(key, value), else: System.delete_env(key)
      end)
    end)

    {:ok, user} =
      Mydia.Accounts.create_user(%{
        email: "usenet-admin@example.com",
        username: "usenet_admin",
        password_hash: "$2b$12$test",
        role: "admin"
      })

    {:ok, token, _} = Mydia.Auth.Guardian.encode_and_sign(user)
    conn = conn |> init_test_session(%{}) |> put_session(:guardian_default_token, token)
    %{conn: conn}
  end

  test "native setup lives in existing clients screen and offers provider settings", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/admin/clients")
    assert has_element?(view, "#built-in-usenet", "Built-in Usenet")
    view |> element("#built-in-usenet button", "Configure") |> render_click()
    assert has_element?(view, "#usenet-form")
    view |> element("button[phx-click=usenet_add_provider]") |> render_click()
    assert has_element?(view, "input[name='usenet[providers][0][host]']")

    assert has_element?(
             view,
             "input[name='usenet[providers][0][password]'][type=password][value='']"
           )

    assert has_element?(view, "button[phx-click=usenet_test]", "Test providers")
    refute render(view) =~ "Upload NZB"
  end

  test "common fields follow torrent labels and order without internal engine settings", %{
    conn: conn
  } do
    {:ok, view, _} = live(conn, ~p"/admin/clients")
    render_click(element(view, "#usenet-configure"))
    html = render(element(view, "#usenet-form"))

    labels =
      html |> Floki.parse_fragment!() |> Floki.find("legend label") |> Enum.map(&Floki.text/1)

    assert Enum.take(labels, 4) == [
             "Run the built-in client",
             "Download path",
             "Keep free (GB)",
             "Download limit (KiB/s)"
           ]

    refute has_element?(view, "input[name='usenet[state_path]']")
    refute has_element?(view, "input[name='usenet[api_port]']")
    refute html =~ "Download staging directory"
    assert has_element?(view, "#usenet-source-download_path", "Default")
    render_click(element(view, "#usenet-enabled-true"))
    assert has_element?(view, "input[name='usenet[enabled]'][value=true]")
    refute Usenet.config().enabled
    render_click(element(view, "#usenet-enabled-false"))
    assert has_element?(view, "input[name='usenet[enabled]'][value=false]")
    refute has_element?(view, "#usenet-enabled-automatic")
  end

  test "environment-owned fields use the shared source badge and cannot be edited", %{conn: conn} do
    key = "MYDIA_USENET_DOWNLOAD_PATH"
    previous = System.get_env(key)
    System.put_env(key, "/downloads")

    on_exit(fn ->
      if previous, do: System.put_env(key, previous), else: System.delete_env(key)
    end)

    {:ok, view, _} = live(conn, ~p"/admin/clients")
    render_click(element(view, "#usenet-configure"))
    assert has_element?(view, "#usenet-source-download_path", "ENV")
    assert has_element?(view, "#usenet-field-download_path[disabled]")
    assert has_element?(view, "#usenet-source-download_path[title*='MYDIA_USENET_DOWNLOAD_PATH']")
  end

  test "configured Usenet is listed with the other clients and uses their health checks", %{
    conn: conn
  } do
    bypass = Bypass.open()

    Bypass.stub(bypass, "GET", "/health", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(200, ~s({"version":"fixture"}))
    end)

    Bypass.stub(bypass, "GET", "/downloads", fn conn ->
      conn |> Plug.Conn.put_resp_content_type("application/json") |> Plug.Conn.resp(200, "[]")
    end)

    config = %{
      Mydia.Config.Schema.defaults()
      | built_in_usenet: %BuiltInUsenet{
          enabled: true,
          api_port: bypass.port,
          providers: [%UsenetProvider{id: "primary", host: "news.example.test"}]
        }
    }

    Application.put_env(:mydia, :runtime_config, config)
    [client] = Usenet.client_configs()
    {:ok, view, _} = live(conn, ~p"/admin/clients")
    assert has_element?(view, "[id='download-client-#{client.id}']", "Built-in Usenet")
    assert has_element?(view, "[id='download-client-#{client.id}']", "Healthy")
    assert has_element?(view, "[id='test-download-client-#{client.id}']")
    assert has_element?(view, "[id='delete-download-client-#{client.id}'][disabled]")
    send(view.pid, {:usenet_status, :ready})
    assert has_element?(view, "#usenet-state-badge.badge-success", "Running")
    assert has_element?(view, "#usenet-engine-state", "Running")
    assert has_element?(view, "#usenet-provider-state", "1")
    refute has_element?(view, "#usenet-state-badge", "Enabled")
    send(view.pid, {:usenet_status, :starting})
    assert has_element?(view, "#usenet-state-badge.badge-warning", "Starting")
  end

  test "Downloads uses native processing stage labels" do
    alias MydiaWeb.DownloadsLive.ListView

    for {stage, label} <- [{"repairing", "Repairing"}, {"extracting", "Extracting"}] do
      assert {_, ^label} =
               ListView.status_badge(%{
                 status: "checking",
                 processing_stage: stage,
                 stalled_since: nil
               })
    end
  end
end
