defmodule Mydia.Downloads.ManagedImportTest do
  use Mydia.DataCase, async: true
  use Oban.Testing, repo: Mydia.Repo
  import Mydia.MediaFixtures
  import Mydia.DownloadsFixtures
  alias Mydia.Downloads.{ImportTracking, Lifecycle, Workspace}
  alias Mydia.Jobs.MediaImport
  alias Mydia.{Downloads, Library, Repo, Settings}
  @moduletag :tmp_dir

  setup %{tmp_dir: root} do
    path = Path.join(root, "library")
    File.mkdir_p!(path)

    {:ok, library} =
      Settings.create_library_path(%{
        path: path,
        type: :movies,
        name: "Movies",
        auto_organize: true
      })

    movie = media_item_fixture(type: "movie", title: "Tracked Movie", year: 2024)

    download =
      download_fixture(
        media_item_id: movie.id,
        library_path_id: library.id,
        completed_at: DateTime.utc_now()
      )

    {:ok, payload} =
      Workspace.prepare(
        %{type: :usenet, download_directory: Path.join(root, "downloads")},
        download.id
      )

    %{download: Repo.reload!(download), payload: payload, library: library}
  end

  test "imports from its recorded workspace with no reachable client and persists completion", %{
    download: d,
    payload: payload
  } do
    file = Path.join(payload, "Tracked.Movie.2024.mkv")
    File.write!(file, "complete video")

    assert {:ok, :imported} =
             perform_job(MediaImport, %{"download_id" => d.id, "use_hardlinks" => false})

    done = Repo.reload!(d)
    assert Lifecycle.complete?(done)
    assert done.processing_progress["completed_files"] == 1
    assert done.processing_progress["completed_bytes"] == byte_size("complete video")
    assert [%{state: "imported", media_file_id: id}] = ImportTracking.files(d.id)
    assert Library.get_media_file!(id).media_item_id == d.media_item_id
    assert File.exists?(file)
    assert :ok = perform_job(MediaImport, %{"download_id" => d.id})
    assert [%{media_file_id: ^id}] = ImportTracking.files(d.id)
  end

  test "uses verified extraction output and never sweeps adjacent downloads", %{
    download: d,
    payload: payload
  } do
    extracted = Workspace.extracted(d.workspace_path)
    File.mkdir_p!(extracted)
    File.write!(Path.join(extracted, "Tracked.Movie.2024.mkv"), "verified output")
    File.write!(Path.join(payload, "unverified.mkv"), "unverified bytes")
    neighbor = Path.join(Path.dirname(d.workspace_path), Ecto.UUID.generate())
    File.mkdir_p!(neighbor)
    File.write!(Path.join(neighbor, "neighbor.mkv"), "belongs elsewhere")
    assert {:ok, :imported} = perform_job(MediaImport, %{"download_id" => d.id})
    assert [%{source_path: path}] = ImportTracking.files(d.id)
    assert path == Path.join(extracted, "Tracked.Movie.2024.mkv")
    assert File.exists?(Path.join(neighbor, "neighbor.mkv"))
    assert File.exists?(Path.join(payload, "unverified.mkv"))
  end

  test "a destination failure retains source and resumes with the same file checkpoint", %{
    download: d,
    payload: payload,
    library: library
  } do
    source = Path.join(payload, "Tracked.Movie.2024.mkv")
    File.write!(source, "retryable media")
    blocked = Path.join(library.path, "Tracked Movie (2024)")
    File.write!(blocked, "occupied")
    args = %{"download_id" => d.id, "use_hardlinks" => false}
    assert {:error, {:destination_not_accessible, ^blocked}} = perform_job(MediaImport, args)
    failed = Repo.reload!(d)
    assert failed.processing_state == "retrying"
    assert failed.import_next_retry_at
    assert File.exists?(source)
    File.rm!(blocked)
    assert {:ok, :imported} = perform_job(MediaImport, args, attempt: 2)
    assert Lifecycle.complete?(Repo.reload!(d))
    assert [%{state: "imported"}] = ImportTracking.files(d.id)
  end

  test "copy progress is measured and cancellation leaves no published partial file", %{
    download: d,
    payload: payload,
    library: library
  } do
    source = Path.join(payload, "large.mkv")
    bytes = :binary.copy("x", 3 * 1024 * 1024 + 17)
    File.write!(source, bytes)
    dest = Path.join(library.path, "large.mkv")
    {:ok, _} = Lifecycle.transition(d.id, "importing", "running")
    ImportTracking.start(d.id, nil, false)
    ImportTracking.prepare([%{size: byte_size(bytes)}])

    assert :import_cancelled =
             catch_throw(
               Mydia.Library.FileOrganizer.place_file(source, dest,
                 use_hardlinks: false,
                 fallback: :copy,
                 on_progress: fn count ->
                   assert count > 0

                   Downloads.update_download(Repo.reload!(d), %{
                     removal_requested_at: DateTime.utc_now()
                   })

                   # Force the heartbeat used by the copy loop, without a wall-clock sleep.
                   assert :cancelled =
                            Lifecycle.progress(
                              d.id,
                              nil,
                              %Mydia.Downloads.Structs.ImportProgress{}
                            )

                   throw(:import_cancelled)
                 end
               )
             )

    refute File.exists?(dest)
    refute File.exists?(Mydia.Library.FileOrganizer.partial_path(dest))
    assert File.read!(source) == bytes
    ImportTracking.stop()
  end
end
