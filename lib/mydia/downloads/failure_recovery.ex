defmodule Mydia.Downloads.FailureRecovery do
  @moduledoc """
  Retains failed sources while making one delayed attempt at an alternative.
  Suppression is scoped to the same library target, never a global source ban.
  """

  import Ecto.Query
  import Mydia.DB, only: [json_extract: 2]

  alias Mydia.Downloads.{Blacklists, Download, ImportFile, Lifecycle, ReleaseBlacklist, Usenet}
  alias Mydia.Downloads.AcquisitionOwnership
  alias Mydia.Downloads.Structs.RecoveryTarget
  alias Mydia.Library.{DownloadImports, MediaFile}
  alias Mydia.Media.{Episode, MediaItem}
  alias Mydia.{DB, Jobs, Repo}

  require Logger

  @cooldown_seconds 1_800
  @marker "failure_recovery"
  @identity_version 1
  @pending_states ~w(available scheduled executing retryable suspended)

  @doc "Restores lifecycle handoffs before deciding which retained failures need recovery."
  def reconcile_all(now) do
    Lifecycle.reconcile()
    reconcile(now)
  end

  @doc "Reconciles both new failures and retained issues from earlier releases."
  def reconcile(now \\ DateTime.utc_now()) do
    eligible_query()
    |> Repo.all()
    |> Enum.map(& &1.media_item_id)
    |> Enum.uniq()
    |> Enum.each(&reconcile_item(&1, now))

    :ok
  end

  defp reconcile_item(id, now) do
    :global.trans({{__MODULE__, id}, self()}, fn ->
      owners =
        eligible_query()
        |> where([d], d.media_item_id == ^id)
        |> Repo.all()
        |> AcquisitionOwnership.lookup()

      Repo.transaction(fn -> recover_monitored_item(id, now, owners) end)
    end)
  rescue
    error ->
      Logger.warning("Could not reconcile retained download failures",
        media_item_id: id,
        error: Exception.message(error)
      )
  end

  defp recover_monitored_item(id, now, owners) do
    item = MediaItem |> where([m], m.id == ^id) |> locked() |> Repo.one()
    if item && item.monitored, do: recover_item(item, now, owners)
  end

  defp recover_item(item, now, owners) do
    failures =
      eligible_query()
      |> where([d], d.media_item_id == ^item.id)
      |> locked()
      |> Repo.all()
      |> Repo.preload(:episode)
      |> without_partial_or_manual_imports()

    {failures, absent_owners} = AcquisitionOwnership.reconcile(failures, owners)

    failures
    |> Mydia.Downloads.FailedGrabRetention.compact(now)
    |> Enum.group_by(&target(&1, item))
    |> Enum.each(fn {target, failures} ->
      if missing_target?(target) and not occupied?(target, absent_owners) do
        recover_target(target, failures, now)
      end
    end)
  end

  defp recover_target(target, failures, now) do
    case Enum.find(failures, &identity_retry?/1) do
      nil ->
        pending = Enum.reject(failures, &is_map(metadata(&1)[@marker]))
        if pending != [], do: schedule(target, pending, now)

      download ->
        # Recheck one retained source first; its import occupies this target
        # again, so another source is neither imported nor downloaded alongside it.
        retry_identity(download)
    end
  end

  defp eligible_query do
    from d in Download,
      where: not is_nil(d.media_item_id),
      where: is_nil(d.imported_at) and is_nil(d.removal_requested_at),
      where:
        (not is_nil(d.error_message) and is_nil(d.completed_at) and
           is_nil(d.download_client_id)) or
          (d.import_failure_reason == "all_files_unresolved" and
             not is_nil(d.import_failed_at) and is_nil(d.import_next_retry_at))
  end

  defp without_partial_or_manual_imports([]), do: []

  defp without_partial_or_manual_imports(downloads) do
    ids = Enum.map(downloads, & &1.id)
    imported = DownloadImports.count_imported_files_by_download(ids)
    active = Jobs.active_full_media_import_download_ids()

    checkpoints =
      from(f in ImportFile,
        where: f.download_id in ^ids,
        where: f.state in ~w(placing placed imported) or not is_nil(f.media_file_id),
        select: f.download_id
      )
      |> Repo.all()
      |> MapSet.new()

    manual =
      from(j in Oban.Job,
        where: j.worker == "Mydia.Jobs.MediaImport",
        where: json_extract(j.args, "$.download_id") in ^ids,
        select: j.args
      )
      |> Repo.all()
      |> Enum.filter(&(is_list(&1["target_files"]) and &1["target_files"] != []))
      |> MapSet.new(& &1["download_id"])

    Enum.reject(downloads, fn download ->
      download.match_status == "partial_pack" or Map.has_key?(imported, download.id) or
        MapSet.member?(checkpoints, download.id) or MapSet.member?(active, download.id) or
        MapSet.member?(manual, download.id) or
        Enum.any?(~w(early_imported_paths early_imported_episode_ids), fn key ->
          List.wrap(metadata(download)[key]) != []
        end)
    end)
  end

  defp identity_retry?(download) do
    download.import_failure_reason == "all_files_unresolved" and
      download.download_client == Usenet.name() and is_binary(download.workspace_path) and
      is_binary(download.download_client_id) and
      metadata(download)["content_identity_recovery"] != @identity_version and
      Path.type(download.workspace_path) == :absolute and
      Mydia.Downloads.Workspace.owns?(download, Path.join(download.workspace_path, "payload"))
  end

  defp retry_identity(download) do
    put_metadata(download, "content_identity_recovery", @identity_version)

    case Lifecycle.retry_import(download) do
      {:ok, _job} -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp schedule(target, failures, now) do
    prior = prior_recoveries(target)

    case Enum.find(prior, &pending_recovery?/1) do
      nil ->
        latest = Enum.reduce(prior, now, &later(marker_time(&1), &2))
        scheduled_at = DateTime.add(later(latest, now), @cooldown_seconds, :second)
        first = Enum.min_by(failures, & &1.id)

        args =
          target_args(target)
          |> Map.merge(%{"failure_recovery_download_id" => first.id, "recheck" => true})

        changeset =
          worker(target).new(args,
            scheduled_at: scheduled_at,
            unique: [period: :infinity, fields: [:worker, :args], states: :incomplete]
          )

        case Jobs.insert(changeset) do
          {:ok, job} ->
            marker = %{
              "job_id" => job.id,
              "scheduled_at" => DateTime.to_iso8601(scheduled_at),
              "suppress_until" =>
                scheduled_at |> DateTime.add(@cooldown_seconds, :second) |> DateTime.to_iso8601()
            }

            Enum.each(failures, &put_metadata(&1, @marker, marker))

          {:error, reason} ->
            Repo.rollback(reason)
        end

      marker ->
        # One already-pending search covers all failures of this target.
        Enum.each(failures, &put_metadata(&1, @marker, marker))
    end
  end

  defp prior_recoveries(target) do
    Download
    |> where([d], d.media_item_id == ^target.media_item_id)
    |> Repo.all()
    |> Repo.preload(:episode)
    |> Enum.filter(&same_scope?(&1, target))
    |> Enum.map(&metadata(&1)[@marker])
    |> Enum.filter(&is_map/1)
  end

  defp pending_recovery?(%{"job_id" => id}) when is_integer(id) do
    case Repo.get(Oban.Job, id) do
      %{state: state} -> state in @pending_states
      _ -> false
    end
  end

  defp pending_recovery?(_), do: false
  defp marker_time(marker), do: parse_time(marker["scheduled_at"])

  defp target(download, %{type: "movie"}),
    do: %RecoveryTarget{media_item_id: download.media_item_id, type: :movie}

  defp target(%{episode: %Episode{} = episode}, _item), do: episode_target(episode)

  defp target(download, _item) do
    season = metadata(download)["season_number"]

    %RecoveryTarget{
      media_item_id: download.media_item_id,
      type: if(is_integer(season), do: :season, else: :show),
      season_number: season
    }
  end

  defp episode_target(episode),
    do: %RecoveryTarget{
      media_item_id: episode.media_item_id,
      type: :episode,
      episode_id: episode.id,
      season_number: episode.season_number
    }

  defp target_args(%{type: :movie, media_item_id: id}),
    do: %{"mode" => "specific", "media_item_id" => id}

  defp target_args(%{type: :episode, episode_id: id}),
    do: %{"mode" => "specific", "episode_id" => id}

  defp target_args(%{type: :season, media_item_id: id, season_number: season}),
    do: %{"mode" => "season", "media_item_id" => id, "season_number" => season}

  defp target_args(%{media_item_id: id}), do: %{"mode" => "show", "media_item_id" => id}

  defp worker(%{type: :movie}), do: Mydia.Jobs.MovieSearch
  defp worker(_), do: Mydia.Jobs.TVShowSearch

  defp occupied?(target, absent_owners) do
    active_ids = Download.occupying() |> select([d], d.id)

    # A workspace can already belong to an accepted client job whose ID was
    # never persisted. An error alone does not prove that submission failed.
    from(d in Download,
      where: d.media_item_id == ^target.media_item_id,
      where:
        d.id in subquery(active_ids) or
          (is_nil(d.completed_at) and is_nil(d.download_client_id) and
             not is_nil(d.error_message) and not is_nil(d.workspace_path) and
             d.workspace_path != "" and is_nil(d.removal_requested_at))
    )
    |> Repo.all()
    |> Repo.preload(:episode)
    |> Enum.any?(&(same_scope?(&1, target) and not MapSet.member?(absent_owners, &1.id)))
  end

  defp missing_target?(%{type: :movie, media_item_id: id}) do
    not Repo.exists?(
      from f in MediaFile,
        where: f.media_item_id == ^id and is_nil(f.trashed_at) and is_nil(f.extra_kind)
    )
  end

  defp missing_target?(target) do
    today = Date.utc_today()

    available =
      from f in MediaFile.versions(),
        join: e in assoc(f, :episodes),
        select: e.id

    query =
      from e in Episode,
        where: e.media_item_id == ^target.media_item_id and e.monitored,
        where: is_nil(e.air_date) or e.air_date <= ^today,
        where: e.id not in subquery(available)

    query = if target.episode_id, do: where(query, [e], e.id == ^target.episode_id), else: query

    query =
      if target.season_number,
        do: where(query, [e], e.season_number == ^target.season_number),
        else: query

    Repo.exists?(query)
  end

  defp same_scope?(download, %{type: :movie}), do: download.episode_id == nil
  defp same_scope?(_download, %{type: :show}), do: true

  defp same_scope?(%{episode: %Episode{} = episode}, target) do
    if target.episode_id,
      do: target.episode_id == episode.id,
      else: target.season_number == episode.season_number
  end

  defp same_scope?(download, target) do
    season = metadata(download)["season_number"]
    is_nil(season) or season == target.season_number
  end

  @doc "Applies global release bans, then retained-failure suppression before automatic ranking."
  def reject_unavailable(results, context) do
    results
    |> Blacklists.reject_blacklisted(blacklist_context(context))
    |> reject_failed(context)
  end

  defp blacklist_context(context) do
    case context[:movie] do
      %{id: id} ->
        [movie_id: id]

      _ ->
        [
          episode_id: context_id(context[:episode]),
          media_item_id: context_id(context[:media_item])
        ]
    end
  end

  defp context_id(%{id: id}), do: id
  defp context_id(_), do: nil

  @doc "Filters retained failed sources for automatic selection of the same target."
  def reject_failed(results, context, now \\ DateTime.utc_now()) do
    case context_target(context) do
      nil -> results
      target -> reject_for_target(results, target, now)
    end
  end

  defp reject_for_target(results, target, now) do
    failures =
      eligible_query()
      |> where([d], d.media_item_id == ^target.media_item_id)
      |> Repo.all()
      |> Repo.preload(:episode)
      |> Enum.filter(&(same_scope?(&1, target) and suppressed?(&1, now)))

    keys = failures |> Enum.flat_map(&download_keys/1) |> MapSet.new()

    hashes =
      failures
      |> Enum.map(&Blacklists.download_info_hash/1)
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    Enum.reject(results, fn result ->
      hash = Blacklists.info_hash_from_url(result.download_url)
      MapSet.member?(hashes, hash) or Enum.any?(release_keys(result), &MapSet.member?(keys, &1))
    end)
  end

  defp context_target(context) do
    cond do
      movie = context[:movie] ->
        %RecoveryTarget{media_item_id: movie.id, type: :movie}

      episode = context[:episode] ->
        episode_target(episode)

      item = context[:media_item] ->
        %RecoveryTarget{
          media_item_id: item.id,
          type: :season,
          season_number: context[:season_number]
        }

      true ->
        nil
    end
  end

  defp suppressed?(%{import_failure_reason: "all_files_unresolved"}, _now), do: true

  defp suppressed?(download, now) do
    marker = metadata(download)[@marker] || %{}
    failed_at = download.processing_updated_at || download.updated_at || download.inserted_at

    expires =
      later(
        parse_time(marker["suppress_until"]),
        DateTime.add(failed_at, @cooldown_seconds, :second)
      )

    DateTime.compare(expires, now) == :gt or pending_recovery?(marker)
  end

  defp download_keys(download) do
    indexer = download.indexer || metadata(download)["indexer"]
    primary = metadata(download)["guid"]
    fallback = Blacklists.download_ban_opts(download)[:fallback_guid]
    keyed(indexer, Enum.reject([primary, fallback], &is_nil/1))
  end

  defp release_keys(result), do: keyed(result.indexer, Blacklists.release_guids(result))

  defp keyed(indexer, guids) when is_binary(indexer) and indexer != "",
    do: Enum.map(guids, &{ReleaseBlacklist.normalize_indexer(indexer), &1})

  defp keyed(_, _), do: []

  defp put_metadata(download, key, value) do
    download
    |> Download.changeset(%{metadata: Map.put(metadata(download), key, value)})
    |> Repo.update!()
  end

  defp metadata(download), do: download.metadata || %{}
  defp locked(query), do: if(DB.postgres?(), do: lock(query, "FOR UPDATE"), else: query)

  defp parse_time(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, time, _} -> time
      _ -> nil
    end
  end

  defp parse_time(_), do: nil
  defp later(nil, right), do: right
  defp later(left, nil), do: left
  defp later(left, right), do: if(DateTime.compare(left, right) == :gt, do: left, else: right)
end
