defmodule MydiaWeb.AdminUsenetTest do
  use MydiaWeb.ConnCase, async: false
  import Phoenix.LiveViewTest

  test "native setup lives in existing clients screen and offers provider settings", %{conn: conn} do
    {:ok, user} =
      Mydia.Accounts.create_user(%{
        email: "usenet-admin@example.com",
        username: "usenet_admin",
        password_hash: "$2b$12$test",
        role: "admin"
      })

    {:ok, token, _} = Mydia.Auth.Guardian.encode_and_sign(user)
    conn = conn |> init_test_session(%{}) |> put_session(:guardian_default_token, token)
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
