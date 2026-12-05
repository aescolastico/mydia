defmodule Mydia.Jobs.MediaImportContentIdentificationTest do
  use Mydia.DataCase, async: true
  use Oban.Testing, repo: Mydia.Repo

  import Mydia.DownloadsFixtures
  import Mydia.MediaFixtures

  alias Mydia.Downloads.{ImportTracking, Lifecycle, Workspace}
  alias Mydia.Jobs.MediaImport
  alias Mydia.Library.MediaFile
  alias Mydia.{Library, Repo, Settings}

  @moduletag :tmp_dir

  setup_all do
    ffmpeg = System.find_executable("ffmpeg")
    assert ffmpeg, "Content-identification integration tests require ffmpeg"
    assert System.find_executable("ffprobe"), "Content-identification tests require ffprobe"
    %{ffmpeg: ffmpeg}
  end

  setup %{tmp_dir: root} do
    library_root = Path.join(root, "library")
    File.mkdir_p!(library_root)

    {:ok, library} =
      Settings.create_library_path(%{
        path: library_root,
        type: :series,
        name: "Series",
        auto_organize: false,
        auto_rename: false
      })

    show = media_item_fixture(type: "tv_show", title: "Dynasties", year: 2018)

    [first, second] =
      for {number, title} <- [{1, "Chimpanzee"}, {2, "Emperor"}] do
        episode_fixture(
          media_item_id: show.id,
          season_number: 1,
          episode_number: number,
          title: title
        )
      end

    %{library: library, show: show, first: first, second: second}
  end

  test "extensionless video imports using its title and retains its original checkpoint", ctx do
    {download, payload} = managed_download(ctx)
    source = video(ctx, payload, "file_72fc98dbd7bf84dd", "Dynasties S01E02 Emperor")
    original = File.read!(source)

    assert {:ok, :imported} = run_import(download)

    media_file = imported_file(download, source, ctx.second)
    assert Path.extname(media_file.relative_path) == ".mkv"
    assert File.read!(MediaFile.absolute_path(media_file)) == original
    assert File.read!(source) == original
    assert Lifecycle.complete?(Repo.reload!(download))

    assert :ok = run_import(download)

    assert [%{source_path: ^source, media_file_id: id, state: "imported"}] =
             ImportTracking.files(download.id)

    assert id == media_file.id
    assert [%{id: ^id}] = Library.list_media_files(episode_id: ctx.second.id)
  end

  test "wrong extension is corrected when automatic renaming is disabled", ctx do
    {download, payload} = managed_download(ctx)
    source = video(ctx, payload, "file_97b31f43d89c1a00.bin", "Dynasties S01E02 Emperor")

    assert {:ok, :imported} = run_import(download, %{"rename_files" => false})

    media_file = imported_file(download, source, ctx.second)
    assert Path.basename(media_file.relative_path) == "file_97b31f43d89c1a00.bin.mkv"
    assert File.exists?(source)
  end

  test "a failed placement retries the original opaque source without a second checkpoint", ctx do
    {download, payload} = managed_download(ctx)
    source = video(ctx, payload, "file_721be34a.bin", "Dynasties S01E02 Emperor")
    blocked = Path.join(ctx.library.path, "Dynasties")
    File.write!(blocked, "occupied")
    destination = Path.join(blocked, "Season 01")

    assert {:error, {:destination_not_accessible, ^destination}} = run_import(download)

    assert [%{id: checkpoint_id, source_path: ^source, state: "failed"}] =
             ImportTracking.files(download.id)

    assert File.exists?(source)
    File.rm!(blocked)

    assert {:ok, :imported} =
             perform_job(
               MediaImport,
               %{"download_id" => download.id, "use_hardlinks" => false},
               attempt: 2
             )

    media_file = imported_file(download, source, ctx.second)

    assert [%{id: ^checkpoint_id, media_file_id: media_file_id}] =
             ImportTracking.files(download.id)

    assert media_file_id == media_file.id
    assert Path.extname(media_file.relative_path) == ".mkv"
    assert File.exists?(source)
  end

  test "automatic renaming uses the recovered episode and container extension", ctx do
    assert {:ok, _} = Settings.update_library_path(ctx.library, %{auto_rename: true})
    {download, payload} = managed_download(ctx)
    source = video(ctx, payload, "file_afe09132d4c8b570.txt", "Dynasties S01E02 Emperor")

    assert {:ok, :imported} = run_import(download, %{"rename_files" => true})

    media_file = imported_file(download, source, ctx.second)
    name = Path.basename(media_file.relative_path)
    assert name =~ "Dynasties"
    assert name =~ "S01E02"
    assert Path.extname(name) == ".mkv"
    refute name =~ "afe09132d4c8b570"
    assert File.exists?(source)
  end

  test "an opaque filename with a valid extension still recovers its embedded episode", ctx do
    {download, payload} = managed_download(ctx)
    source = video(ctx, payload, "file_72fc98dbd7bf84dd.mkv", "Dynasties S01E02 Emperor")

    assert {:ok, :imported} = run_import(download)
    imported_file(download, source, ctx.second)
    assert [] == Library.list_media_files(episode_id: ctx.first.id)
  end

  test "a season pack resolves each opaque file from its own embedded title", ctx do
    {download, payload} = managed_download(ctx, pack_attrs())
    first_source = video(ctx, payload, "file_972bd18a", "Dynasties S01E01 Chimpanzee")
    second_source = video(ctx, payload, "file_1294ab73.bin", "Dynasties S01E02 Emperor")

    assert {:ok, :imported} = run_import(download)

    first_file = imported_file(download, first_source, ctx.first)
    second_file = imported_file(download, second_source, ctx.second)
    assert first_file.id != second_file.id
    assert length(ImportTracking.files(download.id)) == 2
    assert is_nil(Repo.reload!(download).match_status)
    assert Lifecycle.complete?(Repo.reload!(download))
  end

  test "an embedded title for another show remains unresolved", ctx do
    {download, payload} = managed_download(ctx, episode_id: ctx.second.id)
    source = video(ctx, payload, "file_83a271cf.bin", "Planet Earth S01E02 Mountains")

    assert {:cancel, :all_files_unresolved} = run_import(download)
    assert_unresolved(download, [source], ctx)
  end

  test "embedded episode conflicting with the requested episode remains unresolved", ctx do
    {download, payload} = managed_download(ctx, episode_id: ctx.first.id)
    source = video(ctx, payload, "file_b2d63f90", "Dynasties S01E02 Emperor")

    assert {:cancel, :all_files_unresolved} = run_import(download)
    assert_unresolved(download, [source], ctx)
  end

  test "one tagless video can use the download's explicit episode", ctx do
    {download, payload} = managed_download(ctx, episode_id: ctx.second.id)
    source = video(ctx, payload, "file_a4bb9120.bin")

    assert {:ok, :imported} = run_import(download)
    media_file = imported_file(download, source, ctx.second)
    assert Path.extname(media_file.relative_path) == ".mkv"
  end

  test "a tagless movie uses its known download identity and detected extension", ctx do
    library_root = Path.join(ctx.tmp_dir, "movies")
    File.mkdir_p!(library_root)

    {:ok, library} =
      Settings.create_library_path(%{
        path: library_root,
        type: :movies,
        name: "Movies",
        auto_organize: false,
        auto_rename: false
      })

    movie = media_item_fixture(type: "movie", title: "North Passage", year: 2024)

    {download, payload} =
      managed_download(%{ctx | library: library, show: movie}, title: "North.Passage.2024")

    source = video(ctx, payload, "file_8390cb17.bin")

    assert {:ok, :imported} = run_import(download)

    assert [%{state: "imported", source_path: ^source, media_file_id: id}] =
             ImportTracking.files(download.id)

    media_file = Library.get_media_file!(id) |> Repo.preload(:library_path)
    assert media_file.media_item_id == movie.id
    assert is_nil(media_file.episode_id)
    assert Path.extname(media_file.relative_path) == ".mkv"
    assert File.exists?(MediaFile.absolute_path(media_file))
    assert File.exists?(source)
  end

  test "multiple tagless videos cannot all inherit one download episode", ctx do
    {download, payload} = managed_download(ctx, episode_id: ctx.second.id)
    first = video(ctx, payload, "file_fbe0893a")
    second = video(ctx, payload, "file_e3218b54.bin")

    assert {:cancel, :all_files_unresolved} = run_import(download)
    assert_unresolved(download, [first, second], ctx)
  end

  test "a tagless season pack stays unresolved instead of guessing episode order", ctx do
    {download, payload} = managed_download(ctx, pack_attrs())
    first = video(ctx, payload, "file_271cf83a")
    second = video(ctx, payload, "file_57e09a1c.bin")

    assert {:cancel, :all_files_unresolved} = run_import(download)
    assert_unresolved(download, [first, second], ctx)
  end

  test "a season pack with incomplete embedded identity stays unresolved", ctx do
    {download, payload} = managed_download(ctx, pack_attrs())
    source = video(ctx, payload, "file_5a981c07", "Dynasties")

    assert {:cancel, :all_files_unresolved} = run_import(download)
    assert_unresolved(download, [source], ctx)
  end

  test "malformed embedded episode metadata does not invent an episode", ctx do
    {download, payload} = managed_download(ctx, pack_attrs())
    source = video(ctx, payload, "file_b51a97ce.bin", "Dynasties S01E??")

    assert {:cancel, :all_files_unresolved} = run_import(download)
    assert_unresolved(download, [source], ctx)
  end

  test "audio-only and nonmedia files are not imported as video", ctx do
    {download, payload} = managed_download(ctx, episode_id: ctx.second.id)
    audio(ctx, Path.join(payload, "file_b8ad6720.bin"))
    File.write!(Path.join(payload, "file_982ef013"), "not a media container")

    assert {:cancel, :no_importable_files} = run_import(download)
    assert [] == Library.list_media_files(episode_id: ctx.first.id)
    assert [] == Library.list_media_files(episode_id: ctx.second.id)
    refute Lifecycle.complete?(Repo.reload!(download))
  end

  test "a recognized episode in a pack imports while a tagless file stays available for matching",
       ctx do
    {download, payload} = managed_download(ctx, pack_attrs())
    known = video(ctx, payload, "file_19c562fb", "Dynasties S01E01 Chimpanzee")
    unknown = video(ctx, payload, "file_e0ca72b8.bin")

    assert {:ok, :partial_import} = run_import(download)
    imported_file(download, known, ctx.first)
    assert [] == Library.list_media_files(episode_id: ctx.second.id)
    assert File.exists?(known)
    assert File.exists?(unknown)

    pending = Repo.reload!(download)
    assert pending.match_status == "unresolved_files"
    assert is_nil(pending.imported_at)
    assert [%{"path" => ^unknown}] = pending.metadata["unresolved_files"]
  end

  test "explicit manual matching imports an opaque file with the detected extension", ctx do
    {download, payload} = managed_download(ctx, pack_attrs())
    source = video(ctx, payload, "file_f7239ce0.bin")

    assert {:cancel, :all_files_unresolved} = run_import(download)

    assert {:ok, :imported} =
             run_import(download, %{
               "target_files" => [%{"path" => source, "episode_id" => ctx.second.id}]
             })

    media_file = imported_file(download, source, ctx.second)
    assert Path.extname(media_file.relative_path) == ".mkv"
    assert File.exists?(source)
    assert Lifecycle.complete?(Repo.reload!(download))
    assert is_nil(Repo.reload!(download).match_status)
  end

  defp managed_download(ctx, attrs \\ []) do
    download =
      download_fixture(
        Map.merge(
          %{
            media_item_id: ctx.show.id,
            library_path_id: ctx.library.id,
            title: "Dynasties.S01.2160p",
            completed_at: DateTime.utc_now(),
            metadata: %{}
          },
          Map.new(attrs)
        )
      )

    {:ok, payload} =
      Workspace.prepare(
        %{type: :usenet, download_directory: Path.join(ctx.tmp_dir, "downloads")},
        download.id
      )

    {Repo.reload!(download), payload}
  end

  defp pack_attrs do
    %{metadata: %{"season_pack" => true, "season_number" => 1, "episode_count" => 2}}
  end

  defp run_import(download, extra \\ %{}) do
    perform_job(
      MediaImport,
      Map.merge(%{"download_id" => download.id, "use_hardlinks" => false}, extra)
    )
  end

  defp imported_file(download, source, episode) do
    checkpoints = Enum.filter(ImportTracking.files(download.id), &(&1.source_path == source))
    assert [%{state: "imported", media_file_id: id}] = checkpoints
    media_file = Library.get_media_file!(id) |> Repo.preload(:library_path)
    assert media_file.episode_id == episode.id
    assert File.exists?(MediaFile.absolute_path(media_file))
    media_file
  end

  defp assert_unresolved(download, paths, ctx) do
    pending = Repo.reload!(download)
    assert pending.match_status == "unresolved_files"
    assert is_nil(pending.imported_at)
    refute Lifecycle.complete?(pending)

    assert Enum.sort(Enum.map(pending.metadata["unresolved_files"], & &1["path"])) ==
             Enum.sort(paths)

    assert [] == Library.list_media_files(episode_id: ctx.first.id)
    assert [] == Library.list_media_files(episode_id: ctx.second.id)
    assert Enum.all?(paths, &File.exists?/1)
  end

  defp video(ctx, directory, name, title \\ nil) do
    path = Path.join(directory, name)
    metadata = if title, do: ["-metadata", "title=#{title}"], else: []

    ffmpeg!(
      ctx,
      [
        "-f",
        "lavfi",
        "-i",
        "color=c=blue:s=64x64:r=1",
        "-frames:v",
        "1",
        "-c:v",
        "ffv1",
        "-threads",
        "1",
        "-map_metadata",
        "-1"
      ] ++ metadata ++ ["-f", "matroska", path]
    )

    path
  end

  defp audio(ctx, path) do
    ffmpeg!(ctx, [
      "-f",
      "lavfi",
      "-i",
      "anullsrc=r=8000:cl=mono",
      "-t",
      "0.1",
      "-c:a",
      "pcm_s16le",
      "-f",
      "matroska",
      path
    ])
  end

  defp ffmpeg!(ctx, args) do
    {output, exit_code} =
      System.cmd(ctx.ffmpeg, ["-hide_banner", "-loglevel", "error", "-nostdin", "-y" | args],
        stderr_to_stdout: true
      )

    assert exit_code == 0, "Could not generate media fixture: #{output}"
  end
end
