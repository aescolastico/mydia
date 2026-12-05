defmodule Mydia.Jobs.MediaImport.Identification do
  @moduledoc """
  Recovers importable video and episode identity from content when release names
  are insufficient. Source paths and names remain unchanged throughout import.
  """

  alias Mydia.Downloads
  alias Mydia.Downloads.ImportCandidates
  alias Mydia.Jobs.MediaImport.{Candidate, MovieIdentity, SourceNames}
  alias Mydia.Library.{ContentProbe, ReleaseParser, Text}
  alias Mydia.Library.ReleaseParser.TargetContext
  alias Mydia.Library.Structs.ContentProbeResult

  @probe_concurrency 4
  @sidecar_extensions ~w(.nfo .sfv .par2 .nzb .srt .ass .ssa .sub .idx .sup .vtt .jpg .jpeg .png .webp .gif)

  def prepare(files, download, library_type, parser_opts) do
    candidates = Enum.map(files, &candidate(&1, parser_opts))
    ensure_active!(download.id)

    source_names =
      candidates
      |> Enum.filter(&(needs_episode_identity?(&1, download) and not sidecar?(&1)))
      |> SourceNames.for_download(download)

    candidates
    |> Enum.chunk_every(@probe_concurrency)
    |> Enum.flat_map(fn batch ->
      ensure_active!(download.id)

      results =
        Task.async_stream(batch, &identify(&1, download, library_type, source_names),
          max_concurrency: @probe_concurrency,
          timeout: :infinity
        )

      batch
      |> Enum.zip(results)
      |> Enum.flat_map(fn
        {_file, {:ok, candidates}} -> candidates
        {candidate, {:exit, _reason}} -> [unresolved(candidate)]
      end)
    end)
    |> disallow_ambiguous_fallbacks()
  end

  defp ensure_active!(id) do
    case Downloads.get_download(id) do
      %{removal_requested_at: nil} -> :ok
      _ -> throw(:import_cancelled)
    end
  end

  # Manual matching is an explicit override. Recover a useful destination
  # extension when possible, without rejecting an operator's existing choice.
  def for_target(file, library_type) do
    candidate = candidate(file, [])

    if ImportCandidates.importable?(file, library_type) do
      {:ok, candidate}
    else
      case ContentProbe.inspect_file(file.path) do
        {:ok, %ContentProbeResult{video?: true, extension: ext}} when is_binary(ext) ->
          {:ok, with_extension(candidate, ext)}

        _ ->
          {:ok, candidate}
      end
    end
  end

  defp identify(candidate, download, library_type, source_names) do
    accepted? = ImportCandidates.importable?(candidate, library_type)
    needs_identity? = needs_episode_identity?(candidate, download)

    cond do
      accepted? and not needs_identity? ->
        [candidate]

      not accepted? and sidecar?(candidate) ->
        []

      true ->
        probe(candidate, download, accepted?, needs_identity?, source_names[candidate.path])
    end
  end

  defp candidate(file, parser_opts) do
    %Candidate{
      path: file.path,
      name: file.name,
      size: file.size,
      import_name: file.name,
      parsed: ReleaseParser.parse(file.name, parser_opts)
    }
  end

  defp probe(candidate, download, accepted?, needs_identity?, name_hint) do
    case ContentProbe.inspect_file(candidate.path) do
      {:ok, %ContentProbeResult{video?: true, extension: ext} = probe} when is_binary(ext) ->
        candidate = import_extension(candidate, ext, accepted?)
        [identify_content(candidate, probe, download, accepted?, needs_identity?, name_hint)]

      {:ok, %ContentProbeResult{video?: true}} ->
        [unresolved(candidate)]

      {:ok, _non_video} ->
        []

      {:error, _reason} when name_hint == :conflict ->
        [unresolved(candidate)]

      {:error, _reason} when accepted? ->
        # Preserve the established filename path if probing is unavailable. It
        # can still use an explicit, single-episode download as before.
        [download_fallback(candidate, download)]

      {:error, {:not_media, _detail}} ->
        []

      {:error, _reason} ->
        # Unknown is not junk. Keep this source in the required inventory so
        # importing a sibling cannot finalize and delete an unprobed release.
        [unresolved(candidate)]
    end
  end

  defp import_extension(candidate, _extension, true), do: candidate
  defp import_extension(candidate, extension, false), do: with_extension(candidate, extension)

  defp identify_content(candidate, probe, download, _accepted?, true, name_hint),
    do: identify_episode(candidate, probe, download, name_hint)

  defp identify_content(candidate, probe, download, false, false, _name_hint),
    do: validate_recovered_movie(candidate, probe, download)

  defp identify_content(candidate, _probe, _download, true, false, _name_hint), do: candidate

  defp with_extension(candidate, extension) do
    # An unknown suffix may be part of the release name or distinguish two
    # files. Stripping it could collapse release.abc and release.def onto one
    # library path. Library renaming can replace the stem after matching.
    %{candidate | import_name: candidate.name <> extension}
  end

  defp identify_episode(candidate, probe, download, name_hint) do
    embedded = ReleaseParser.parse(probe.title || "")

    if identity_conflict?(probe, embedded, download) do
      unresolved(candidate)
    else
      case episode_number(probe, embedded) do
        {:ok, season, episode} -> apply_episode(candidate, download, season, episode)
        result -> source_episode(candidate, probe, embedded, download, name_hint, result)
      end
    end
  end

  # An NZB subject is usable only after the file has proved to be video. It
  # fills missing episode identity, never replaces a complete embedded identity
  # or contradicts partial tags or the existing source filename.
  defp source_episode(candidate, probe, embedded, download, name_hint, result)
       when is_binary(name_hint) do
    hinted = ReleaseParser.parse(name_hint)

    with false <- identity_conflict?(probe, hinted, download),
         {:ok, season, episode} <- episode_number(probe, hinted),
         true <- compatible_filename?(embedded, season, episode) do
      identified = apply_episode(candidate, download, season, episode)
      if identified.unresolved?, do: identified, else: %{identified | identity: :source}
    else
      :absent when result == :absent -> download_fallback(candidate, download)
      _ -> unresolved(candidate)
    end
  end

  defp source_episode(candidate, _probe, _embedded, download, nil, :absent),
    do: download_fallback(candidate, download)

  defp source_episode(candidate, _probe, _embedded, _download, _name_hint, _result),
    do: unresolved(candidate)

  defp identity_conflict?(probe, embedded, download),
    do:
      probe.identity_conflict? or conflicting_tags?(probe, embedded) or
        conflicting_show?(probe, embedded, download)

  defp episode_number(probe, embedded) do
    season = probe.season || embedded.season
    episodes = if probe.episode, do: [probe.episode], else: embedded.episodes

    case {season, episodes} do
      {nil, nil} ->
        :absent

      {season, [episode]} when is_integer(season) and is_integer(episode) ->
        {:ok, season, episode}

      _ ->
        :ambiguous
    end
  end

  defp apply_episode(candidate, download, season, episode) do
    if matches_download_episode?(download, season, episode) and
         known_episode?(download, season, episode) and
         compatible_filename?(candidate.parsed, season, episode) do
      parsed = %{candidate.parsed | type: :tv_show, season: season, episodes: [episode]}
      %{candidate | parsed: parsed, identity: :metadata}
    else
      unresolved(candidate)
    end
  end

  defp conflicting_tags?(probe, embedded) do
    (probe.season != nil and embedded.season != nil and probe.season != embedded.season) or
      (probe.episode != nil and embedded.episodes != nil and
         embedded.episodes != [probe.episode])
  end

  defp validate_recovered_movie(candidate, probe, %{media_item: %{type: "movie"} = item}) do
    embedded = ReleaseParser.parse(probe.title || "")

    if probe.identity_conflict? or tv_numbering?(probe, embedded) or
         movie_title_conflict?(embedded, item),
       do: unresolved(candidate),
       else: candidate
  end

  defp validate_recovered_movie(candidate, _probe, _download), do: candidate

  defp tv_numbering?(probe, embedded) do
    season = probe.season || embedded.season
    episodes = if probe.episode, do: [probe.episode], else: embedded.episodes
    is_integer(season) and is_list(episodes) and episodes != []
  end

  defp movie_title_conflict?(%{year: year, title: title}, item)
       when is_integer(year) and is_binary(title) and title != "" do
    titles = [item.title | TargetContext.alt_titles(item)]

    cond do
      is_integer(item.year) and item.year != year -> true
      title_matches?(title, titles) -> false
      true -> not MovieIdentity.confirmed_translation?(item, title, year)
    end
  end

  defp movie_title_conflict?(_embedded, _item), do: false

  defp conflicting_show?(probe, embedded, download) do
    names = [download.media_item.title | TargetContext.alt_titles(download.media_item)]

    # A container title can be an episode title or a muxer's comment. Only treat
    # it as a show claim when it also carries episode numbering; the dedicated
    # show tag always claims a show. Parse unbound so target binding cannot hide
    # a contradictory title.
    claimed = [probe.show, if(embedded.episodes, do: embedded.title)]

    Enum.any?(claimed, fn title ->
      is_binary(title) and String.trim(title) != "" and
        not title_matches?(title, names)
    end)
  end

  defp title_matches?(title, names),
    do: Enum.any?(names, &(Text.normalize_title(&1) == Text.normalize_title(title)))

  defp compatible_filename?(parsed, season, episode) do
    (is_nil(parsed.season) or parsed.season == season) and
      (is_nil(parsed.episodes) or parsed.episodes == [episode])
  end

  defp matches_download_episode?(%{episode: %{season_number: s, episode_number: e}}, s, e),
    do: true

  defp matches_download_episode?(%{episode: nil}, _, _), do: true
  defp matches_download_episode?(_, _, _), do: false

  defp known_episode?(download, season, episode) do
    Enum.any?(download.media_item.episodes, fn known ->
      known.season_number == season and known.episode_number == episode
    end)
  end

  defp download_fallback(candidate, download) do
    case download do
      %{episode: %{season_number: season, episode_number: episode}} ->
        if get_in(download.metadata || %{}, ["season_pack"]) != true and
             compatible_filename?(candidate.parsed, season, episode) do
          parsed = %{candidate.parsed | type: :tv_show, season: season, episodes: [episode]}
          %{candidate | parsed: parsed, identity: :download}
        else
          unresolved(candidate)
        end

      _ ->
        unresolved(candidate)
    end
  end

  defp disallow_ambiguous_fallbacks([candidate]), do: [candidate]

  defp disallow_ambiguous_fallbacks(candidates) do
    Enum.map(candidates, fn
      %{identity: :download} = candidate -> unresolved(candidate)
      candidate -> candidate
    end)
  end

  defp unresolved(candidate), do: %{candidate | unresolved?: true}

  defp sidecar?(candidate),
    do: String.downcase(Path.extname(candidate.name)) in @sidecar_extensions

  defp needs_episode_identity?(candidate, download),
    do: tv?(download) and not episode_identified?(candidate.parsed)

  defp tv?(%{media_item: %{type: "tv_show"}}), do: true
  defp tv?(_), do: false

  defp episode_identified?(%{season: season, episodes: [_ | _]}) when is_integer(season),
    do: true

  defp episode_identified?(_), do: false
end
