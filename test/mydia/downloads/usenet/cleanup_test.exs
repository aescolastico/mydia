defmodule Mydia.Downloads.Usenet.CleanupTest do
  use Mydia.DataCase, async: false
  use Oban.Testing, repo: Mydia.Repo
  import Mydia.DownloadsFixtures
  import Mydia.MediaFixtures
  alias Mydia.Config.Schema.BuiltInUsenet
  alias Mydia.Downloads.Usenet
  alias Mydia.Jobs.UsenetCleanup

  setup do
    bypass = Bypass.open()
    previous = Mydia.Settings.get_runtime_config()
    previous_key = Usenet.key()

    Application.put_env(:mydia, :runtime_config, %{
      previous
      | built_in_usenet: %BuiltInUsenet{enabled: true, api_port: bypass.port}
    })

    Usenet.put_key("test-key")

    on_exit(fn ->
      Application.put_env(:mydia, :runtime_config, previous)
      Usenet.put_key(previous_key)
    end)

    %{bypass: bypass}
  end

  test "untracked terminal failure is removed even when no replacement exists", %{bypass: bypass} do
    movie = media_item_fixture()

    failed =
      download_fixture(%{
        media_item_id: movie.id,
        download_client: Usenet.name(),
        download_client_id: "7"
      })

    assert {:ok, _} = Usenet.Recovery.delete_failed(failed)
    [job] = all_enqueued(worker: UsenetCleanup)
    refute Usenet.Recovery.replacement_queued?(job.args)

    Bypass.expect_once(bypass, "GET", "/downloads/7", fn conn ->
      Plug.Conn.resp(conn, 200, Jason.encode!(%{id: "7", state: "failed"}))
      |> Plug.Conn.put_resp_header("content-type", "application/json")
    end)

    Bypass.expect_once(bypass, "DELETE", "/downloads/7", fn conn ->
      assert conn.query_string == "delete_files=true&only_failed=true"
      Plug.Conn.resp(conn, 200, "{}")
    end)

    assert :ok = UsenetCleanup.perform(job)
  end

  test "reclaimed app ownership prevents cleanup without contacting the engine" do
    download = download_fixture(%{download_client: Usenet.name(), download_client_id: "7"})

    assert :ok =
             UsenetCleanup.perform(%Oban.Job{
               args: %{
                 "client_id" => "7",
                 "download_id" => download.id
               }
             })
  end

  test "resumed engine job is preserved", %{bypass: bypass} do
    Bypass.expect_once(bypass, "GET", "/downloads/7", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(200, Jason.encode!(%{id: "7", state: "downloading"}))
    end)

    assert :ok =
             UsenetCleanup.perform(%Oban.Job{
               args: %{
                 "client_id" => "7",
                 "download_id" => Ecto.UUID.generate()
               }
             })
  end
end
