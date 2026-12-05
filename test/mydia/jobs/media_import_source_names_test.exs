defmodule Mydia.Jobs.MediaImportSourceNamesTest do
  use Mydia.DataCase, async: false

  import Mydia.DownloadsFixtures
  import Mydia.MediaFixtures

  alias Mydia.Config.Schema.BuiltInUsenet
  alias Mydia.Downloads.{Client, Usenet}
  alias Mydia.Downloads.Structs.{FileHint, FileHints}
  alias Mydia.Jobs.MediaImport.{FileImport, Identification}

  @moduletag :tmp_dir
  @native_id "115"
  @names ~w(file_a16ea8cb1eb64b7 file_2e3c985c5798a038 file_39f4c9531bcdc994 file_1f24f7d42a6d9e48)

  setup ctx do
    previous_runtime = Mydia.Settings.get_runtime_config()
    previous_probe = Application.fetch_env(:mydia, :ffprobe_path)
    previous_key = Usenet.key()
    bypass = Bypass.open()
    workspace = Path.join(ctx.tmp_dir, Ecto.UUID.generate())
    File.mkdir_p!(Path.join(workspace, "payload"))

    Application.put_env(:mydia, :runtime_config, %{
      previous_runtime
      | built_in_usenet: %BuiltInUsenet{enabled: true, api_port: bypass.port}
    })

    Usenet.put_key("test-source-name-key")

    on_exit(fn ->
      Application.put_env(:mydia, :runtime_config, previous_runtime)
      Usenet.put_key(previous_key)

      case previous_probe do
        {:ok, value} -> Application.put_env(:mydia, :ffprobe_path, value)
        :error -> Application.delete_env(:mydia, :ffprobe_path)
      end
    end)

    parent = self()

    Bypass.stub(bypass, "GET", "/downloads/#{@native_id}/files", fn conn ->
      send(parent, :manifest_requested)
      Plug.Conn.resp(conn, 503, "unavailable")
    end)

    media = media_item_fixture(type: "tv_show", title: "Our Living World", year: 2024)

    episodes =
      for episode <- 1..4 do
        episode_fixture(media_item_id: media.id, season_number: 1, episode_number: episode)
      end

    download =
      download_fixture(
        media_item_id: media.id,
        title: "Our.Living.World.S01.2160p.NF.WEB-DL",
        download_client: Usenet.name(),
        download_client_id: @native_id,
        workspace_path: workspace,
        metadata: %{"season_pack" => true}
      )
      |> Repo.preload([:episode, media_item: :episodes])

    %{bypass: bypass, workspace: workspace, download: download, episodes: episodes}
  end

  test "a historical opaque pack uses one manifest and preserves all four source paths", ctx do
    files = Enum.map(@names, &source(ctx, &1))

    hints =
      files
      |> Enum.with_index(1)
      |> Enum.map(fn {file, episode} -> hint(file, release_name(episode)) end)

    expect_hints(ctx, hints)
    candidates = identify(ctx, files)

    assert Enum.map(candidates, & &1.parsed.episodes) == [[1], [2], [3], [4]]
    assert Enum.all?(candidates, &(&1.identity == :source and not &1.unresolved?))
    assert Enum.map(candidates, & &1.path) == Enum.map(files, & &1.path)
    assert Enum.map(candidates, & &1.name) == @names
    assert Enum.all?(candidates, &(&1.import_name == &1.name <> ".mkv"))
    assert Enum.all?(files, &(File.read!(&1.path) == "unchanged source"))
  end

  test "an unrelated workspace cannot lend a filename to this import", ctx do
    file = source(ctx)
    expect_hints(ctx, [hint(file, release_name(1))], ctx.workspace <> "-other")
    assert [candidate] = identify(ctx, [file])
    assert candidate.unresolved?
  end

  test "only an exact discovered path can receive a hint", ctx do
    file = source(ctx)
    other = source(ctx, "undiscovered")
    expect_hints(ctx, [hint(other, release_name(1))])
    assert [candidate] = identify(ctx, [file])
    assert candidate.unresolved?
  end

  test "conflicting hints block fallback to an explicitly requested singleton episode", ctx do
    ctx = singleton(ctx)
    file = source(ctx)
    expect_hints(ctx, [hint(file, release_name(1)), hint(file, release_name(2))])
    assert [candidate] = identify(ctx, [file])
    assert candidate.unresolved?
  end

  test "conflicting hints block singleton fallback when a recognized video cannot be probed",
       ctx do
    ctx = singleton(ctx)
    file = source(ctx, "opaque.mkv")
    expect_hints(ctx, [hint(file, release_name(1)), hint(file, release_name(2))])
    Application.put_env(:mydia, :ffprobe_path, Path.join(ctx.tmp_dir, "missing-ffprobe"))

    assert [candidate] = prepare(ctx, [file])
    assert candidate.unresolved?
  end

  test "identical duplicate hints do not create a conflict", ctx do
    ctx = singleton(ctx)
    file = source(ctx)
    expect_hints(ctx, [hint(file, release_name(1)), hint(file, release_name(1))])
    assert [candidate] = identify(ctx, [file])
    refute candidate.unresolved?
    assert candidate.identity == :source
    assert candidate.parsed.episodes == [1]
  end

  test "an uninformative hint preserves explicit singleton fallback for tagless video", ctx do
    ctx = singleton(ctx)
    file = source(ctx)
    expect_hints(ctx, [hint(file, "opaque-original")])
    assert [candidate] = identify(ctx, [file])
    refute candidate.unresolved?
    assert candidate.identity == :download
    assert candidate.parsed.season == 1
    assert candidate.parsed.episodes == [1]
  end

  test "an uninformative hint cannot hide partial embedded identity with singleton fallback",
       ctx do
    ctx = singleton(ctx)
    file = source(ctx)
    expect_hints(ctx, [hint(file, "opaque-original")])
    assert [candidate] = identify(ctx, [file], %{"title" => "Our Living World S02"})
    assert candidate.unresolved?
  end

  test "a partial source hint cannot fall back to an explicitly requested singleton episode",
       ctx do
    ctx = singleton(ctx)
    file = source(ctx)
    expect_hints(ctx, [hint(file, "Our.Living.World.S01.mkv")])
    assert [candidate] = identify(ctx, [file])
    assert candidate.unresolved?
  end

  test "unsafe filename hints cannot establish episode identity", ctx do
    files = Enum.map(@names, &source(ctx, &1))

    names = [
      "../" <> release_name(1),
      "folder/" <> release_name(2),
      "folder\\" <> release_name(3),
      "\0" <> release_name(4)
    ]

    expect_hints(ctx, Enum.zip_with(files, names, &hint/2))
    assert Enum.all?(identify(ctx, files), & &1.unresolved?)
  end

  test "another show's title and unknown episodes remain unresolved", ctx do
    files = @names |> Enum.take(2) |> Enum.map(&source(ctx, &1))

    expect_hints(ctx, [
      hint(Enum.at(files, 0), "Another.Show.S01E01.mkv"),
      hint(Enum.at(files, 1), release_name(99))
    ])

    assert Enum.all?(identify(ctx, files), & &1.unresolved?)
  end

  test "a hint cannot change an explicitly requested episode", ctx do
    file = source(ctx)
    expect_hints(ctx, [hint(file, release_name(2))])
    download = %{ctx.download | episode: hd(ctx.episodes), episode_id: hd(ctx.episodes).id}
    assert [candidate] = identify(%{ctx | download: download}, [file])
    assert candidate.unresolved?
  end

  test "a hint cannot contradict dedicated show metadata", ctx do
    file = source(ctx)
    expect_hints(ctx, [hint(file, release_name(1))])
    assert [candidate] = identify(ctx, [file], %{"show" => "Another Show"})
    assert candidate.unresolved?
  end

  test "a hint cannot contradict partial season or embedded episode metadata", ctx do
    file = source(ctx)
    expect_hints(ctx, [hint(file, release_name(1))])
    assert [candidate] = identify(ctx, [file], %{"season_number" => "2"})
    assert candidate.unresolved?
  end

  test "an embedded episode without its season cannot be replaced by a different hint", ctx do
    file = source(ctx)
    expect_hints(ctx, [hint(file, release_name(1))])
    assert [candidate] = identify(ctx, [file], %{"episode_number" => "2"})
    assert candidate.unresolved?
  end

  test "conflicting embedded tag aliases cannot be repaired by a source hint", ctx do
    file = source(ctx)
    expect_hints(ctx, [hint(file, release_name(1))])
    assert [candidate] = identify(ctx, [file], %{"season" => "1", "season_number" => "2"})
    assert candidate.unresolved?
  end

  test "complete embedded identity takes precedence over a conflicting source hint", ctx do
    file = source(ctx)
    expect_hints(ctx, [hint(file, release_name(1))])
    assert [candidate] = identify(ctx, [file], %{"title" => "Our Living World S01E02"})
    refute candidate.unresolved?
    assert candidate.identity == :metadata
    assert candidate.parsed.episodes == [2]
  end

  test "trusted episode filenames never request the manifest", ctx do
    file = source(ctx, release_name(1))
    assert [candidate] = identify(ctx, [file])
    refute candidate.unresolved?
    assert candidate.identity == :filename
    refute_received :manifest_requested
  end

  test "partial source filenames cannot be overridden by a different hinted season", ctx do
    file = source(ctx, "Our.Living.World.S02.mkv")
    expect_hints(ctx, [hint(file, release_name(1))])
    assert [candidate] = identify(ctx, [file])
    assert candidate.unresolved?
  end

  test "non-native clients and legacy workspaces never request filename hints", ctx do
    file = source(ctx)

    for download <- [
          %{ctx.download | download_client: "SABnzbd"},
          %{ctx.download | workspace_path: nil}
        ] do
      assert [candidate] = identify(%{ctx | download: download}, [file])
      assert candidate.unresolved?
    end

    refute_received :manifest_requested
  end

  test "outside payload files and symlinked sources cannot acquire a manifest hint", ctx do
    outside = Path.join(ctx.tmp_dir, "outside")
    File.write!(outside, "outside source")
    linked = Path.join([ctx.workspace, "payload", "linked"])
    File.ln_s!(outside, linked)

    for path <- [outside, linked] do
      file = %{path: path, name: Path.basename(path), size: 14}
      assert [candidate] = identify(ctx, [file])
      assert candidate.unresolved?
    end

    refute_received :manifest_requested
  end

  test "an unavailable or older engine leaves the import unresolved without retry", ctx do
    assert [candidate] = identify(ctx, [source(ctx)])
    assert candidate.unresolved?
    assert_received :manifest_requested
    refute_received :manifest_requested
  end

  test "a valid hint cannot make an audio-only file importable", ctx do
    file = source(ctx)
    expect_hints(ctx, [hint(file, release_name(1))])
    assert [] = identify(ctx, [file], %{}, "audio")
  end

  test "client parses hints into structs and keeps authentication on the native endpoint", ctx do
    file = source(ctx)
    expect_hints(ctx, [hint(file, release_name(1))])

    assert {:ok, %FileHints{workspace_path: workspace, files: [%FileHint{} = hint]}} =
             Client.Usenet.file_hints(%{port: ctx.bypass.port, api_key: Usenet.key()}, @native_id)

    assert workspace == ctx.workspace
    assert hint.path == file.path
    assert hint.name_hint == release_name(1)
  end

  test "malformed manifest data is ignored", ctx do
    expect_hints(ctx, [%{path: 42, name_hint: release_name(1)}])
    assert [candidate] = identify(ctx, [source(ctx)])
    assert candidate.unresolved?
  end

  defp source(ctx, name \\ "file_a16ea8cb1eb64b7") do
    path = Path.join([ctx.workspace, "payload", name])
    File.write!(path, "unchanged source")
    %{path: path, name: name, size: File.stat!(path).size}
  end

  defp release_name(episode),
    do:
      "Our.Living.World.S01E#{String.pad_leading(to_string(episode), 2, "0")}.2024.2160p.NF.WEB-DL.DDP5.1.Atmos.DV.HDR.H.265-HHWEB.mkv"

  defp hint(file, name), do: %{path: file.path, name_hint: name}

  defp singleton(ctx) do
    episode = hd(ctx.episodes)

    download = %{
      ctx.download
      | episode: episode,
        episode_id: episode.id,
        metadata: %{"season_pack" => false}
    }

    %{ctx | download: download}
  end

  defp expect_hints(ctx, files, workspace \\ nil) do
    Bypass.expect_once(ctx.bypass, "GET", "/downloads/#{@native_id}/files", fn conn ->
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer test-source-name-key"]

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{workspace_path: workspace || ctx.workspace, files: files})
      )
    end)
  end

  defp identify(ctx, files, tags \\ %{}, stream_type \\ "video") do
    probe = %{
      streams: [%{codec_type: stream_type, codec_name: "hevc"}],
      format: %{format_name: "matroska,webm", duration: "2979.200000", tags: tags}
    }

    path = Path.join(ctx.tmp_dir, "ffprobe")
    json = Jason.encode!(probe) |> String.replace("'", "'\\''")
    File.write!(path, "#!/bin/sh\nprintf '%s' '#{json}'\n")
    File.chmod!(path, 0o755)
    Application.put_env(:mydia, :ffprobe_path, path)

    prepare(ctx, files)
  end

  defp prepare(ctx, files) do
    Identification.prepare(
      files,
      ctx.download,
      :series,
      FileImport.parser_opts_for(ctx.download)
    )
  end
end
