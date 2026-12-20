defmodule Mydia.Downloads.Usenet.ImportTest do
  use Mydia.DataCase, async: false
  use Oban.Testing, repo: Mydia.Repo
  import Mydia.DownloadsFixtures
  import Mydia.MediaFixtures
  alias Mydia.Downloads.Usenet
  alias Mydia.Config.Schema.BuiltInUsenet
  @moduletag :tmp_dir

  test "normal import consumes only verified job output and cleans up after placement", %{
    tmp_dir: root
  } do
    bypass = Bypass.open()
    library = Path.join(root, "library")
    owned = Path.join(root, "staging/incomplete/download_1")
    extracted = Path.join(owned, "extracted")
    neighbour = Path.join(root, "staging/incomplete/download_2/Other.mkv")
    File.mkdir_p!(extracted)
    File.mkdir_p!(Path.dirname(neighbour))
    File.mkdir_p!(library)
    File.write!(Path.join(extracted, "Silo.S01E01.Pilot.1080p.mkv"), "verified fixture media")
    File.write!(Path.join(owned, "release.zip"), "retained archive")
    File.write!(neighbour, "unrelated download")

    {:ok, _} =
      Mydia.Settings.create_library_path(%{path: library, type: :series, monitored: true})

    media = media_item_fixture(%{type: "tv_show", title: "Silo", year: 2023})

    episode =
      episode_fixture(%{
        media_item_id: media.id,
        season_number: 1,
        episode_number: 1,
        title: "Pilot"
      })

    download =
      download_fixture(%{
        media_item_id: media.id,
        episode_id: episode.id,
        title: "Silo.S01E01.Pilot.1080p",
        download_client: Usenet.name(),
        download_client_id: "1",
        completed_at: DateTime.utc_now()
      })

    previous = Mydia.Settings.get_runtime_config()
    previous_key = Usenet.key()

    Application.put_env(:mydia, :runtime_config, %{
      previous
      | built_in_usenet: %BuiltInUsenet{
          enabled: true,
          api_port: bypass.port,
          download_path: Path.join(root, "staging")
        }
    })

    Usenet.put_key("test-key")

    on_exit(fn ->
      Application.put_env(:mydia, :runtime_config, previous)
      Usenet.put_key(previous_key)
    end)

    Bypass.stub(bypass, "GET", "/downloads/1", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{
          id: "1",
          name: download.title,
          state: "complete",
          path: extracted,
          progress: 100,
          size: 22
        })
      )
    end)

    Bypass.expect_once(bypass, "DELETE", "/downloads/1", fn conn ->
      assert conn.query_string == "delete_files=true"

      assert Enum.any?(
               Path.wildcard(Path.join(library, "**/*.mkv")),
               &(File.read!(&1) == "verified fixture media")
             )

      File.rm_rf!(owned)

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(200, ~s({"ok":true}))
    end)

    assert {:ok, :imported} =
             perform_job(Mydia.Jobs.MediaImport, %{
               "download_id" => download.id,
               "save_path" => extracted
             })

    updated = Mydia.Downloads.get_download!(download.id)
    assert updated.imported_at
    assert updated.client_removed_at
    assert File.exists?(neighbour)
    refute File.exists?(owned)
  end

  test "failed staging cleanup is durable while the native client is unavailable" do
    media = media_item_fixture(%{type: "movie"})

    failed =
      download_fixture(%{
        media_item_id: media.id,
        download_client: Usenet.name(),
        download_client_id: "7"
      })

    assert {:ok, _} = Usenet.Recovery.delete_failed(failed)
    assert_enqueued(worker: Mydia.Jobs.MovieSearch, args: %{media_item_id: media.id})
    [cleanup] = all_enqueued(worker: Mydia.Jobs.UsenetCleanup)
    refute Usenet.Recovery.replacement_queued?(cleanup.args)
    assert {:snooze, 60} = Mydia.Jobs.UsenetCleanup.perform(cleanup)
    download_fixture(%{media_item_id: media.id, download_client_id: "replacement"})
    assert Usenet.Recovery.replacement_queued?(cleanup.args)
  end
end
