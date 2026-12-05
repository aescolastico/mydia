defmodule Mydia.Jobs.MediaImportIdentificationSafetyTest do
  # The probe executable and timeout are application-wide configuration.
  use Mydia.DataCase, async: false
  use Oban.Testing, repo: Mydia.Repo

  import Mydia.DownloadsFixtures
  import Mydia.MediaFixtures

  alias Mydia.Downloads.{ImportTracking, Lifecycle, Workspace}
  alias Mydia.Jobs.MediaImport
  alias Mydia.Jobs.MediaImport.{Args, FileImport, Identification, Placement}
  alias Mydia.Library.MediaFile
  alias Mydia.{Downloads, Library, Repo, Settings}

  @moduletag :tmp_dir

  setup %{tmp_dir: root} do
    previous =
      Map.new([:ffprobe_path, :content_probe_timeout_ms], fn key ->
        {key, Application.fetch_env(:mydia, key)}
      end)

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:mydia, key, value)
        {key, :error} -> Application.delete_env(:mydia, key)
      end)
    end)

    path = Path.join(root, "library")
    File.mkdir_p!(path)

    {:ok, library} =
      Settings.create_library_path(%{
        path: path,
        name: "Series",
        type: :series,
        auto_organize: false,
        auto_rename: false
      })

    show = media_item_fixture(type: "tv_show", title: "Dynasties", year: 2018)

    first = episode_fixture(media_item_id: show.id, season_number: 1, episode_number: 1)
    second = episode_fixture(media_item_id: show.id, season_number: 1, episode_number: 2)

    %{library: library, show: show, first: first, second: second}
  end

  test "a timed-out sibling remains required after another recovered file imports", ctx do
    assert_uncertain_sibling(ctx, :timeout)
  end

  test "malformed probe output cannot silently shrink the required inventory", ctx do
    assert_uncertain_sibling(ctx, :malformed)
  end

  test "an operational probe failure cannot finalize a partially identified download", ctx do
    assert_uncertain_sibling(ctx, :operational)
  end

  test "confirmed video in an unsupported container stays available for manual recovery", ctx do
    assert_uncertain_sibling(
      ctx,
      {:json,
       %{
         "streams" => [%{"codec_type" => "video", "codec_name" => "h264"}],
         "format" => %{"format_name" => "h264", "duration" => "1200"}
       }}
    )
  end

  test "opaque suffixes sharing a stem produce distinct files and episode associations", ctx do
    {download, payload} = managed_download(ctx)
    first_source = source(payload, "release.abc", "first episode bytes")
    second_source = source(payload, "release.def", "second episode bytes")

    stub_probe(ctx, [
      {"release.abc", video("Dynasties S01E01 Chimpanzee")},
      {"release.def", video("Dynasties S01E02 Emperor")}
    ])

    assert {:ok, :imported} = run_import(download)
    assert Lifecycle.complete?(Repo.reload!(download))

    first_file = media_file_for(download, first_source)
    second_file = media_file_for(download, second_source)
    assert first_file.episode_id == ctx.first.id
    assert second_file.episode_id == ctx.second.id
    assert first_file.id != second_file.id
    assert first_file.relative_path != second_file.relative_path
    assert Path.basename(first_file.relative_path) == "release.abc.mkv"
    assert Path.basename(second_file.relative_path) == "release.def.mkv"
    assert File.read!(MediaFile.absolute_path(first_file)) == File.read!(first_source)
    assert File.read!(MediaFile.absolute_path(second_file)) == File.read!(second_source)
  end

  test "identical opaque basenames in separate source folders retain their distinct episodes",
       ctx do
    {download, payload} = managed_download(ctx)
    {first_source, second_source} = same_basename_sources(payload)

    stub_probe(
      ctx,
      [
        {first_source, video("Dynasties S01E01 Chimpanzee")},
        {second_source, video("Dynasties S01E02 Emperor")}
      ],
      :path
    )

    assert {:ok, :imported} = run_import(download)
    assert_distinct_episode_files(download, first_source, second_source, ctx)
    assert Lifecycle.complete?(Repo.reload!(download))
  end

  test "a twelve-episode opaque pack does not exhaust a shared basename's conflict budget", ctx do
    episodes =
      [ctx.first, ctx.second] ++
        for number <- 3..12 do
          episode_fixture(media_item_id: ctx.show.id, season_number: 1, episode_number: number)
        end

    {download, payload} =
      managed_download(ctx,
        metadata: %{"season_pack" => true, "season_number" => 1, "episode_count" => 12}
      )

    sources =
      Enum.map(episodes, fn episode ->
        number = episode.episode_number |> Integer.to_string() |> String.pad_leading(2, "0")
        dir = Path.join(payload, number)
        File.mkdir_p!(dir)
        {source(dir, "payload.bin", "episode #{number}"), episode}
      end)

    stub_probe(
      ctx,
      Enum.map(sources, fn {path, episode} ->
        {path, video("Dynasties S01E#{episode.episode_number}")}
      end),
      :path
    )

    assert {:ok, :imported} = run_import(download)
    assert Lifecycle.complete?(Repo.reload!(download))

    imported =
      Enum.map(sources, fn {path, episode} ->
        file = media_file_for(download, path)
        assert file.episode_id == episode.id
        assert File.read!(MediaFile.absolute_path(file)) == File.read!(path)
        {path, episode, file}
      end)

    assert imported |> Enum.map(fn {_, _, file} -> file.id end) |> Enum.uniq() |> length() == 12

    assert imported
           |> Enum.map(fn {_, _, file} -> file.relative_path end)
           |> Enum.uniq()
           |> length() == 12

    {path, episode, qualified} =
      Enum.find(imported, fn {_, _, file} ->
        Path.basename(file.relative_path) != "payload.bin.mkv"
      end)

    number = episode.episode_number |> Integer.to_string() |> String.pad_leading(2, "0")
    assert Path.basename(qualified.relative_path) == "payload.bin.S01E#{number}.mkv"
    dest_dir = qualified |> MediaFile.absolute_path() |> Path.dirname()

    # Bypass the completed source checkpoint to exercise actual placement on
    # retry, including lookup of the deterministic episode-qualified path.
    assert {:ok, retried} = place_again(download, path, episode, ctx.library, dest_dir)
    assert retried.id == qualified.id
    assert length(Path.wildcard(Path.join(dest_dir, "*.mkv"))) == 12
  end

  test "an occupied episode-qualified destination keeps the ten-suffix limit", ctx do
    {download, payload} = managed_download(ctx)
    {first_source, second_source} = same_basename_sources(payload)
    sources = [{first_source, ctx.first}, {second_source, ctx.second}]

    stub_probe(
      ctx,
      Enum.map(sources, fn {path, episode} ->
        {path, video("Dynasties S01E#{episode.episode_number}")}
      end),
      :path
    )

    assert {:ok, :imported} = run_import(download)

    {path, episode, qualified} =
      sources
      |> Enum.map(fn {path, episode} -> {path, episode, media_file_for(download, path)} end)
      |> Enum.find(fn {_, _, file} -> Path.basename(file.relative_path) != "payload.bin.mkv" end)

    qualified_path = MediaFile.absolute_path(qualified)
    original_bytes = File.read!(qualified_path)
    File.write!(path, "a different and longer episode release")
    stem = Path.rootname(qualified_path)

    for number <- 1..10 do
      File.write!("#{stem}.#{number}.mkv", "occupied")
    end

    assert {:error, {:too_many_conflicts, ^qualified_path}} =
             place_again(download, path, episode, ctx.library, Path.dirname(qualified_path))

    refute File.exists?("#{stem}.11.mkv")
    assert File.read!(qualified_path) == original_bytes
  end

  test "manual assignments keep same-sized same-basename sources on their chosen episodes", ctx do
    {download, payload} = managed_download(ctx)
    {first_source, second_source} = same_basename_sources(payload)

    stub_probe(ctx, [
      {"payload.bin", video(nil)}
    ])

    assert {:cancel, :all_files_unresolved} = run_import(download)

    assert {:ok, :imported} =
             perform_job(MediaImport, %{
               "download_id" => download.id,
               "use_hardlinks" => false,
               "rename_files" => false,
               "target_files" => [
                 %{"path" => first_source, "episode_id" => ctx.first.id},
                 %{"path" => second_source, "episode_id" => ctx.second.id}
               ]
             })

    assert_distinct_episode_files(download, first_source, second_source, ctx)
    assert Lifecycle.complete?(Repo.reload!(download))
  end

  test "conflicting episode aliases block fallback to an explicit requested episode", ctx do
    {download, payload} =
      managed_download(ctx, episode_id: ctx.second.id, metadata: %{})

    path = source(payload, "file_cf17ac80.bin")

    stub_probe(ctx, [
      {"file_cf17ac80.bin", video(nil, %{"episode_sort" => "1", "episode_number" => "2"})}
    ])

    assert {:cancel, :all_files_unresolved} = run_import(download)
    assert_blocked(download, path)
    assert [] == Library.list_media_files(episode_id: ctx.second.id)
  end

  test "conflicting season aliases cannot be overridden by a matching embedded title", ctx do
    {download, payload} = managed_download(ctx)
    path = source(payload, "file_3b92a0fd.bin")

    stub_probe(ctx, [
      {"file_3b92a0fd.bin",
       video("Dynasties S01E02 Emperor", %{"season_number" => "1", "season" => "2"})}
    ])

    assert {:cancel, :all_files_unresolved} = run_import(download)
    assert_blocked(download, path)
    assert [] == Library.list_media_files(episode_id: ctx.second.id)
  end

  test "a recovered TV episode cannot inherit a movie download's identity", ctx do
    assert_movie_conflict(ctx, "Dynasties S01E02 Emperor")
  end

  test "a recovered movie with another title and year stays unresolved", ctx do
    assert_movie_conflict(ctx, "South Passage 2024")
  end

  test "a recovered movie with the expected title but a different year stays unresolved", ctx do
    assert_movie_conflict(ctx, "North Passage 1994")
  end

  test "a recovered movie whose embedded title and year match its download imports", ctx do
    {movie, download, payload} = movie_download(ctx)
    path = source(payload, "file_71c4bf9a.bin")
    stub_probe(ctx, [{"file_71c4bf9a.bin", video("North Passage 2024")}])

    assert {:ok, :imported} = run_import(download)
    media_file = media_file_for(download, path)
    assert media_file.media_item_id == movie.id
    assert is_nil(media_file.episode_id)
    assert Path.extname(media_file.relative_path) == ".mkv"
    assert Lifecycle.complete?(Repo.reload!(download))
    assert File.read!(MediaFile.absolute_path(media_file)) == File.read!(path)
  end

  test "a removal request prevents the next group of probes from starting", ctx do
    {download, payload} = managed_download(ctx)
    marker = Path.join(ctx.tmp_dir, "probe-started")
    release = Path.join(ctx.tmp_dir, "release-probes")
    later = Path.join(ctx.tmp_dir, "later-probe-started")

    stub_probe(ctx, [
      {"file_batch_1.bin", {:gate, marker, release, video("Dynasties S01E01")}},
      {"file_batch_2.bin", video("Dynasties S01E01")},
      {"file_batch_3.bin", video("Dynasties S01E01")},
      {"file_batch_4.bin", video("Dynasties S01E01")},
      {"file_batch_5.bin", {:mark, later, video("Dynasties S01E02")}}
    ])

    files =
      for n <- 1..5 do
        path = source(payload, "file_batch_#{n}.bin")
        %{path: path, name: Path.basename(path), size: File.stat!(path).size}
      end

    download = Repo.preload(download, [{:media_item, :episodes}, :episode])
    parent = self()

    remover =
      Task.async(fn ->
        await_file(marker)

        {:ok, _} =
          Downloads.update_download(download, %{removal_requested_at: DateTime.utc_now()})

        send(parent, :removal_recorded)
        File.write!(release, "continue")
      end)

    assert :import_cancelled =
             catch_throw(
               Identification.prepare(
                 files,
                 download,
                 :series,
                 FileImport.parser_opts_for(download)
               )
             )

    Task.await(remover)
    assert_received :removal_recorded
    refute File.exists?(later)
    assert [] == ImportTracking.files(download.id)
  end

  defp assert_uncertain_sibling(ctx, failure) do
    {download, payload} = managed_download(ctx)
    known = source(payload, "file_81dca743.bin")
    uncertain = source(payload, "file_a73c8d14.bin")
    Application.put_env(:mydia, :content_probe_timeout_ms, 500)

    stub_probe(ctx, [
      {"file_81dca743.bin", video("Dynasties S01E01 Chimpanzee")},
      {"file_a73c8d14.bin", failure}
    ])

    assert {:ok, :partial_import} = run_import(download)
    assert media_file_for(download, known).episode_id == ctx.first.id
    assert_blocked(download, uncertain)
    assert File.exists?(known)
    assert [] == Library.list_media_files(episode_id: ctx.second.id)
  end

  defp assert_movie_conflict(ctx, title) do
    {movie, download, payload} = movie_download(ctx)
    path = source(payload, "file_273acf90.bin")
    stub_probe(ctx, [{"file_273acf90.bin", video(title)}])

    assert {:cancel, :all_files_unresolved} = run_import(download)
    assert_blocked(download, path)
    assert [] == Library.list_media_files(media_item_id: movie.id)
  end

  defp movie_download(ctx) do
    path = Path.join(ctx.tmp_dir, "movies")
    File.mkdir_p!(path)

    {:ok, library} =
      Settings.create_library_path(%{
        path: path,
        name: "Movies",
        type: :movies,
        auto_organize: false,
        auto_rename: false
      })

    movie = media_item_fixture(type: "movie", title: "North Passage", year: 2024)

    {download, payload} =
      managed_download(%{ctx | library: library, show: movie},
        title: "North.Passage.2024",
        metadata: %{}
      )

    {movie, download, payload}
  end

  defp assert_blocked(download, source) do
    pending = Repo.reload!(download)
    assert pending.match_status == "unresolved_files"
    assert is_nil(pending.imported_at)
    refute Lifecycle.complete?(pending)
    assert Enum.any?(pending.metadata["unresolved_files"], &(&1["path"] == source))

    assert Enum.any?(
             ImportTracking.files(download.id),
             &(&1.source_path == source and &1.state == "blocked")
           )

    assert File.exists?(source)
  end

  defp managed_download(ctx, attrs \\ []) do
    download =
      download_fixture(
        Map.merge(
          %{
            media_item_id: ctx.show.id,
            library_path_id: ctx.library.id,
            title: "Dynasties.S01.Pack",
            completed_at: DateTime.utc_now(),
            metadata: %{"season_pack" => true, "season_number" => 1, "episode_count" => 2}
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

  defp source(payload, name, bytes \\ "probe fixture bytes") do
    path = Path.join(payload, name)
    File.write!(path, bytes)
    path
  end

  defp same_basename_sources(payload) do
    first_dir = Path.join(payload, "first")
    second_dir = Path.join(payload, "second")
    File.mkdir_p!(first_dir)
    File.mkdir_p!(second_dir)

    # Equal lengths deliberately defeat a size-only conflict check.
    {source(first_dir, "payload.bin", "episode one"),
     source(second_dir, "payload.bin", "episode two")}
  end

  defp assert_distinct_episode_files(download, first_source, second_source, ctx) do
    first_file = media_file_for(download, first_source)
    second_file = media_file_for(download, second_source)
    assert first_file.episode_id == ctx.first.id
    assert second_file.episode_id == ctx.second.id
    assert first_file.id != second_file.id
    assert first_file.relative_path != second_file.relative_path
    assert File.read!(MediaFile.absolute_path(first_file)) == File.read!(first_source)
    assert File.read!(MediaFile.absolute_path(second_file)) == File.read!(second_source)
  end

  defp run_import(download) do
    perform_job(MediaImport, %{
      "download_id" => download.id,
      "use_hardlinks" => false,
      "rename_files" => false
    })
  end

  defp place_again(download, path, episode, library, dest_dir) do
    download = Repo.preload(download, :episode)
    source = %{path: path, name: Path.basename(path), size: File.stat!(path).size}
    assert {:ok, file} = Identification.for_target(source, library.type)

    Placement.import_file_to_destination(file, episode, dest_dir, download, library, %Args{
      download_id: download.id,
      use_hardlinks: false,
      rename_files: false
    })
  end

  defp media_file_for(download, source) do
    assert [%{media_file_id: id, state: "imported"}] =
             Enum.filter(ImportTracking.files(download.id), &(&1.source_path == source))

    Library.get_media_file!(id) |> Repo.preload(:library_path)
  end

  defp video(title, tags \\ %{}) do
    tags = if title, do: Map.put(tags, "title", title), else: tags

    {:json,
     %{
       "streams" => [%{"codec_type" => "video", "codec_name" => "hevc"}],
       "format" => %{"format_name" => "matroska,webm", "duration" => "2981.96", "tags" => tags}
     }}
  end

  defp stub_probe(ctx, entries, input_mode \\ :basename) do
    cases =
      Enum.map_join(entries, "\n", fn {name, response} ->
        "#{shell_quote(name)}) #{probe_response(response)} ;;"
      end)

    path = Path.join(ctx.tmp_dir, "ffprobe")
    input = if input_mode == :path, do: "$input", else: "${input##*/}"

    File.write!(path, """
    #!/bin/sh
    for argument do input=$argument; done
    case "#{input}" in
    #{cases}
    *) printf '%s' '{"error":{"code":-1094995529}}'; exit 1 ;;
    esac
    """)

    File.chmod!(path, 0o755)
    Application.put_env(:mydia, :ffprobe_path, path)
  end

  defp probe_response({:json, response}),
    do: "printf '%s' #{shell_quote(Jason.encode!(response))}"

  defp probe_response(:timeout), do: "exec sleep 5"
  defp probe_response(:malformed), do: "printf '%s' 'invalid JSON'"
  defp probe_response(:operational), do: "printf '%s' '{\"error\":{\"code\":-13}}'; exit 1"

  defp probe_response({:gate, marker, release, response}) do
    "touch #{shell_quote(marker)}; while [ ! -f #{shell_quote(release)} ]; do sleep 0.01; done; " <>
      probe_response(response)
  end

  defp probe_response({:mark, marker, response}),
    do: "touch #{shell_quote(marker)}; " <> probe_response(response)

  defp shell_quote(value), do: "'" <> String.replace(value, "'", "'\\''") <> "'"

  defp await_file(path, attempts \\ 300)
  defp await_file(_path, 0), do: flunk("probe did not reach the synchronization point")

  defp await_file(path, attempts) do
    unless File.exists?(path) do
      Process.sleep(10)
      await_file(path, attempts - 1)
    end
  end
end
