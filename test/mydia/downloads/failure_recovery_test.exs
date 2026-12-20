defmodule Mydia.Downloads.FailureRecoveryTest do
  use Mydia.DataCase, async: false
  use Oban.Testing, repo: Mydia.Repo

  import Mydia.DownloadsFixtures
  import Mydia.MediaFixtures

  alias Mydia.Downloads.{Download, FailureRecovery, ImportFile, ReleaseBlacklist, Usenet}
  alias Mydia.Indexers.SearchResult
  alias Mydia.Jobs.{MediaImport, MovieSearch, TVShowSearch}

  @moduletag :tmp_dir
  @now ~U[2026-12-05 18:00:00Z]

  test "finished duplicate fetch failures retire to history, retaining newest source evidence" do
    movie = media_item_fixture()
    metadata = %{"guid" => "source", "download_protocol" => "nzb"}
    first = failed(movie, metadata: metadata, inserted_at: DateTime.add(@now, -86_400, :second))
    second = failed(movie, metadata: metadata, inserted_at: DateTime.add(@now, -43_200, :second))
    FailureRecovery.reconcile(@now)
    assert [job] = all_enqueued(worker: MovieSearch)
    Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id), set: [state: "completed"])

    FailureRecovery.reconcile(DateTime.add(@now, 3_601, :second))

    refute Repo.get(Download, first.id)
    assert Repo.get!(Download, second.id)

    assert Repo.exists?(
             from e in Mydia.Events.Event,
               where: e.resource_id == ^movie.id and e.type == "download.failed"
           )

    FailureRecovery.reconcile(DateTime.add(@now, 7_200, :second))

    assert Repo.aggregate(
             from(e in Mydia.Events.Event,
               where: e.resource_id == ^movie.id and e.type == "download.failed"
             ),
             :count
           ) == 1
  end

  test "duplicate fetch retention preserves pending recovery and workspace evidence" do
    movie = media_item_fixture()
    metadata = %{"guid" => "source", "download_protocol" => "nzb"}
    first = failed(movie, metadata: metadata, inserted_at: DateTime.add(@now, -86_400, :second))
    _second = failed(movie, metadata: metadata)
    FailureRecovery.reconcile(@now)
    assert [job] = all_enqueued(worker: MovieSearch)
    FailureRecovery.reconcile(DateTime.add(@now, 3_601, :second))
    assert Repo.get!(Download, first.id)
    Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id), set: [state: "completed"])
    first = Repo.get!(Download, first.id)
    Repo.update!(Ecto.Changeset.change(first, workspace_path: "/unverified/owned-workspace"))
    FailureRecovery.reconcile(DateTime.add(@now, 7_200, :second))
    assert Repo.get!(Download, first.id)
  end

  test "historical failed acquisitions schedule one delayed alternative without removing evidence" do
    movie = media_item_fixture()
    failed = failed(movie, inserted_at: DateTime.add(@now, -86_400, :second))

    assert :ok = FailureRecovery.reconcile(@now)
    assert [job] = all_enqueued(worker: MovieSearch)
    assert job.args["media_item_id"] == movie.id
    assert job.args["failure_recovery_download_id"] == failed.id
    assert job.args["recheck"]
    assert DateTime.compare(job.scheduled_at, DateTime.add(@now, 1_800, :second)) == :eq

    retained = Repo.get!(Download, failed.id)
    assert retained.error_message == failed.error_message
    assert retained.metadata["failure_recovery"]["job_id"] == job.id
    assert Repo.aggregate(ReleaseBlacklist, :count) == 0

    FailureRecovery.reconcile(DateTime.add(@now, 3_600, :second))
    assert [same_job] = all_enqueued(worker: MovieSearch)
    assert same_job.id == job.id
  end

  test "multiple retained failures of one target share one search and pending new failures coalesce" do
    movie = media_item_fixture()
    first = failed(movie)
    second = failed(movie, title: "Another failed source")
    FailureRecovery.reconcile(@now)
    assert [job] = all_enqueued(worker: MovieSearch)

    third = failed(movie, title: "Third failed source")
    FailureRecovery.reconcile(DateTime.add(@now, 60, :second))

    for download <- [first, second, third] do
      assert Repo.get!(Download, download.id).metadata["failure_recovery"]["job_id"] == job.id
    end

    assert [_] = all_enqueued(worker: MovieSearch)
  end

  test "new failures after a recovery cannot start an immediate replacement loop" do
    movie = media_item_fixture()
    failed(movie)
    FailureRecovery.reconcile(@now)
    assert [job] = all_enqueued(worker: MovieSearch)
    Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id), set: [state: "completed"])

    failed(movie, title: "The replacement also failed")
    FailureRecovery.reconcile(DateTime.add(@now, 1_801, :second))
    assert [next] = all_enqueued(worker: MovieSearch)
    assert DateTime.diff(next.scheduled_at, job.scheduled_at, :second) >= 1_800

    Repo.update_all(from(j in Oban.Job, where: j.id == ^next.id), set: [state: "completed"])
    FailureRecovery.reconcile(DateTime.add(@now, 86_400, :second))
    assert [] = all_enqueued(worker: MovieSearch)
  end

  test "operational acquisition failures get only temporary target-scoped avoidance" do
    movie = media_item_fixture()
    failed(movie, error_message: "Download client authentication failed")
    result = release()

    assert [] = FailureRecovery.reject_failed([result], [movie: movie], @now)

    assert [^result] =
             FailureRecovery.reject_failed([result], [movie: media_item_fixture()], @now)

    assert [^result] =
             FailureRecovery.reject_failed(
               [result],
               [movie: movie],
               DateTime.add(@now, 1_801, :second)
             )

    assert Repo.aggregate(ReleaseBlacklist, :count) == 0
  end

  test "a scheduled replacement still excludes its failed source after the ordinary cooldown" do
    movie = media_item_fixture()
    failed(movie)
    FailureRecovery.reconcile(@now)
    result = release()

    assert [] =
             FailureRecovery.reject_failed(
               [result],
               [movie: movie],
               DateTime.add(@now, 1_801, :second)
             )
  end

  test "unresolved sources remain suppressed while their issue is retained" do
    movie = media_item_fixture()
    unresolved(movie)
    bad = release()
    other = release(guid: "different", title: "Different release", size: 2_000)

    assert [^other] =
             FailureRecovery.reject_failed(
               [bad, other],
               [movie: movie],
               DateTime.add(@now, 86_400, :second)
             )
  end

  test "retained suppression follows fallback keys and magnet hashes without becoming global" do
    movie = media_item_fixture()
    hash = String.duplicate("a", 40)

    failed(movie,
      download_url: "magnet:?xt=urn:btih:" <> hash,
      metadata: %{"guid" => "old-mirror", "size" => 1_000}
    )

    renamed_guid = release(guid: "new-mirror")

    other_indexer =
      release(indexer: "Other", guid: "elsewhere", download_url: "magnet:?xt=urn:btih:" <> hash)

    assert [] = FailureRecovery.reject_failed([renamed_guid, other_indexer], [movie: movie], @now)
    assert Repo.aggregate(ReleaseBlacklist, :count) == 0
  end

  test "season recovery is scoped to that season and suppression does not affect other episodes" do
    show = media_item_fixture(type: "tv_show")

    first =
      episode_fixture(
        media_item_id: show.id,
        season_number: 1,
        episode_number: 1,
        air_date: ~D[2020-01-01]
      )

    second =
      episode_fixture(
        media_item_id: show.id,
        season_number: 2,
        episode_number: 1,
        air_date: ~D[2020-01-01]
      )

    unresolved(show,
      metadata: %{
        "guid" => "source",
        "size" => 1_000,
        "season_pack" => true,
        "season_number" => 1
      }
    )

    FailureRecovery.reconcile(@now)
    assert [job] = all_enqueued(worker: TVShowSearch)
    assert job.args["mode"] == "season"
    assert job.args["season_number"] == 1
    result = release()
    assert [] = FailureRecovery.reject_failed([result], [episode: first], @now)
    assert [^result] = FailureRecovery.reject_failed([result], [episode: second], @now)
  end

  test "active downloads and already satisfied targets do not create replacements" do
    active_movie = media_item_fixture()
    failed(active_movie)
    download_fixture(media_item_id: active_movie.id)

    owned_movie = media_item_fixture()
    failed(owned_movie)
    media_file_fixture(media_item_id: owned_movie.id)

    unmonitored = media_item_fixture(monitored: false)
    failed(unmonitored)

    removed = failed(media_item_fixture())
    Repo.update!(Ecto.Changeset.change(removed, removal_requested_at: @now))

    FailureRecovery.reconcile(@now)
    assert [] = all_enqueued(worker: MovieSearch)
  end

  test "secondary episode links satisfy both episode and season recovery targets" do
    show = media_item_fixture(type: "tv_show")

    first =
      episode_fixture(
        media_item_id: show.id,
        season_number: 1,
        episode_number: 1,
        air_date: ~D[2020-01-01]
      )

    second =
      episode_fixture(
        media_item_id: show.id,
        season_number: 1,
        episode_number: 2,
        air_date: ~D[2020-01-01]
      )

    combined = media_file_fixture(episode_id: first.id)
    {:ok, _} = Mydia.Library.add_episode_links(combined, [second.id])

    episode_failure = failed(show, episode_id: second.id)
    season_failure = failed(show, metadata: %{"season_pack" => true, "season_number" => 1})

    FailureRecovery.reconcile(@now)
    assert [] = all_enqueued(worker: TVShowSearch)
    refute Repo.get!(Download, episode_failure.id).metadata["failure_recovery"]
    refute Repo.get!(Download, season_failure.id).metadata["failure_recovery"]
  end

  test "an unknown air date allows episode recovery while a future date still waits" do
    show = media_item_fixture(type: "tv_show")

    undated =
      episode_fixture(media_item_id: show.id, season_number: 1, episode_number: 1, air_date: nil)

    future =
      episode_fixture(
        media_item_id: show.id,
        season_number: 1,
        episode_number: 2,
        air_date: ~D[2099-01-01]
      )

    failed(show, episode_id: undated.id)
    future_failure = failed(show, episode_id: future.id)

    FailureRecovery.reconcile(@now)
    assert [job] = all_enqueued(worker: TVShowSearch)
    assert job.args["episode_id"] == undated.id
    refute Repo.get!(Download, future_failure.id).metadata["failure_recovery"]
  end

  test "native unresolved video retries identification once before replacing its source", ctx do
    movie = media_item_fixture()
    workspace = Path.join(ctx.tmp_dir, "workspace")
    File.mkdir_p!(Path.join(workspace, "payload"))
    source = Path.join([workspace, "payload", "opaque"])
    File.write!(source, "retained video")

    download =
      unresolved(movie,
        download_client: Usenet.name(),
        download_client_id: "111",
        workspace_path: workspace
      )

    FailureRecovery.reconcile(@now)
    assert [] = all_enqueued(worker: MovieSearch)
    assert [job] = all_enqueued(worker: MediaImport, args: %{download_id: download.id})
    updated = Repo.get!(Download, download.id)
    assert updated.metadata["content_identity_recovery"] == 1
    assert updated.import_failed_at == nil
    assert File.read!(source) == "retained video"

    FailureRecovery.reconcile(@now)
    assert [_] = all_enqueued(worker: MediaImport)

    Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id), set: [state: "cancelled"])

    Repo.update!(
      Ecto.Changeset.change(updated,
        import_failed_at: @now,
        import_failure_reason: "all_files_unresolved",
        import_next_retry_at: nil,
        processing_state: "blocked"
      )
    )

    FailureRecovery.reconcile(@now)
    assert [] = all_enqueued(worker: MediaImport)
    assert [_] = all_enqueued(worker: MovieSearch)
    assert File.read!(source) == "retained video"
  end

  test "partial successes, manual mappings and active imports are left intact", ctx do
    for evidence <- [:early, :checkpoint, :provenance, :manual, :active] do
      movie = media_item_fixture()
      workspace = Path.join(ctx.tmp_dir, Atom.to_string(evidence))
      File.mkdir_p!(Path.join(workspace, "payload"))

      download =
        unresolved(movie,
          download_client: Usenet.name(),
          workspace_path: workspace
        )

      protect_partial(download, movie, evidence)
    end

    existing = Repo.aggregate(Oban.Job, :count)
    FailureRecovery.reconcile(@now)
    assert Repo.aggregate(Oban.Job, :count) == existing
    assert [] = all_enqueued(worker: MovieSearch)
  end

  test "identification retry also respects another occupying download", ctx do
    movie = media_item_fixture()
    workspace = Path.join(ctx.tmp_dir, "busy-target")
    File.mkdir_p!(Path.join(workspace, "payload"))

    download = unresolved(movie, download_client: Usenet.name(), workspace_path: workspace)
    download_fixture(media_item_id: movie.id)
    FailureRecovery.reconcile(@now)

    assert [] = all_enqueued(worker: MediaImport)
    refute Repo.get!(Download, download.id).metadata["content_identity_recovery"]
  end

  test "an acquisition with allocated ownership is not duplicated after losing its client ID",
       ctx do
    movie = media_item_fixture()
    download = failed(movie, workspace_path: Path.join(ctx.tmp_dir, "uncertain-owner"))

    FailureRecovery.reconcile(@now)
    assert [] = all_enqueued(worker: MovieSearch)
    refute Repo.get!(Download, download.id).metadata["failure_recovery"]
  end

  defp protect_partial(download, _movie, :early) do
    Repo.update!(
      Ecto.Changeset.change(download,
        metadata: Map.put(download.metadata, "early_imported_paths", ["source"])
      )
    )
  end

  defp protect_partial(download, _movie, :checkpoint) do
    Repo.insert!(%ImportFile{
      download_id: download.id,
      source_path: "source",
      source_size: 1,
      state: "placed"
    })
  end

  defp protect_partial(download, movie, :provenance) do
    media_file_fixture(
      media_item_id: movie.id,
      metadata: %{"duration" => 1, "imported_from_download_id" => download.id}
    )
  end

  defp protect_partial(download, _movie, :manual) do
    MediaImport.new(%{"download_id" => download.id, "target_files" => [%{"path" => "source"}]})
    |> Ecto.Changeset.put_change(:state, "cancelled")
    |> Repo.insert!()
  end

  defp protect_partial(download, _movie, :active) do
    MediaImport.new(%{"download_id" => download.id}) |> Repo.insert!()
  end

  defp failed(movie, opts \\ []) do
    attrs =
      Enum.into(opts, %{
        media_item_id: movie.id,
        title: "Retained Release",
        indexer: "Indexer",
        download_client: nil,
        download_client_id: nil,
        error_message: "Acquisition failed",
        processing_updated_at: @now,
        metadata: %{"guid" => "source", "size" => 1_000}
      })

    download_fixture(Map.delete(attrs, :inserted_at))
    |> then(fn download ->
      if attrs[:inserted_at],
        do: Repo.update!(Ecto.Changeset.change(download, inserted_at: attrs.inserted_at)),
        else: download
    end)
  end

  defp unresolved(movie, opts \\ []) do
    opts
    |> Enum.into(%{
      media_item_id: movie.id,
      title: "Retained Release",
      indexer: "Indexer",
      completed_at: @now,
      import_failed_at: @now,
      import_failure_reason: "all_files_unresolved",
      import_next_retry_at: nil,
      match_status: "unresolved_files",
      metadata: %{"guid" => "source", "size" => 1_000}
    })
    |> download_fixture()
  end

  defp release(opts \\ []) do
    struct!(
      SearchResult,
      Enum.into(opts, %{
        title: "Retained Release",
        indexer: "Indexer",
        guid: "source",
        size: 1_000,
        seeders: 0,
        leechers: 0,
        download_url: "https://example.test/release"
      })
    )
  end
end
