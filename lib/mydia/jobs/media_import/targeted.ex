defmodule Mydia.Jobs.MediaImport.Targeted do
  @moduledoc false
  require Logger
  alias Mydia.{Media, Downloads}
  alias Mydia.Accounts.Scope
  alias Mydia.Downloads.{ClientRemoval, ImportTracking, Lifecycle}
  alias Mydia.Jobs.MediaImport.{FileImport, Identification, Paths, Placement}
  alias Mydia.MediaServer.Notifier, as: MediaServerNotifier

  def run(download, target_files, args) do
    case Paths.determine_library_path(download) do
      nil -> {:error, :no_library_path}
      library -> import_targets(download, target_files, library, args)
    end
  end

  def place(download, target, library_path, args) do
    path = target["path"]
    episode_id = target["episode_id"]

    if File.exists?(path) do
      episode = if episode_id, do: Media.get_episode!(Scope.system(), episode_id), else: nil
      file = %{path: path, name: Path.basename(path), size: File.stat!(path).size}

      # Build destination path for this episode
      dest_dir =
        if episode && download.media_item do
          base_dir = Paths.build_series_base_path(download.media_item, library_path, episode)

          Paths.season_dir(base_dir, download.media_item, library_path, episode.season_number)
        else
          Paths.build_destination_path(download, library_path)
        end

      with {:ok, file} <- Identification.for_target(file, library_path.type) do
        place_tracked(file, episode, dest_dir, download, library_path, args)
      end
    else
      Logger.warning("Target file no longer exists", path: path, download_id: download.id)
      {:error, :file_not_found}
    end
  end

  defp place_tracked(file, episode, dest_dir, download, library_path, args) do
    ImportTracking.with_file(download, file, fn ->
      Placement.import_file_to_destination(file, episode, dest_dir, download, library_path, args)
    end)
  end

  defp import_targets(download, targets, library, args) do
    ImportTracking.prepare(Enum.map(targets, &file_size/1))
    results = Enum.map(targets, &place(download, &1, library, args))
    errors = Enum.filter(results, &match?({:error, _}, &1))

    if errors == [],
      do: finish(download, targets, results, library, args),
      else: {:error, {:partial_import, FileImport.representative_error(errors)}}
  end

  defp file_size(target) do
    case File.stat(target["path"]) do
      {:ok, stat} -> %{size: stat.size, path: target["path"], name: Path.basename(target["path"])}
      _ -> %{size: 0}
    end
  end

  defp finish(download, targets, results, library, args) do
    with :ok <- ImportTracking.check_inventory(download.id),
         do: finish_inventory(download, targets, results, library, args)
  end

  defp finish_inventory(download, targets, results, library, args) do
    download = Downloads.get_download(download.id) || throw(:import_cancelled)
    paths = Enum.map(targets, & &1["path"])
    metadata = download.metadata || %{}
    remaining = Enum.reject(metadata["unresolved_files"] || [], &(&1["path"] in paths))
    placement = Placement.placement_summary(paths, results, library, args)

    metadata =
      metadata
      |> Map.drop(["unresolved_files", "import_candidates", "import_candidates_at"])
      |> Placement.put_placement(placement)
      |> Map.put("unresolved_files", remaining)

    record_and_cleanup(download, metadata, remaining, paths, results, library, args)
  end

  defp record_and_cleanup(download, metadata, remaining, paths, results, library, args) do
    complete? = remaining == [] and not ImportTracking.blocked?(download.id)
    {stage, state} = if complete?, do: {"complete", "complete"}, else: {"importing", "blocked"}

    attrs = %{
      imported_at: if(complete?, do: DateTime.utc_now()),
      match_status: if(complete?, do: nil, else: "unresolved_files"),
      metadata: metadata
    }

    case Lifecycle.transition(download.id, stage, state, attrs) do
      {:ok, updated} ->
        cleanup(complete?, updated, paths, results, library, args)
        MediaServerNotifier.notify_all()
        {:ok, if(complete?, do: :imported, else: :partial_import)}

      {:error, _} ->
        {:error, :import_state_not_recorded}
    end
  end

  defp cleanup(false, _, _, _, _, _), do: :ok

  defp cleanup(true, download, paths, results, library, args) do
    Placement.cleanup_sources(
      Placement.placed_sources(paths, results),
      args,
      download,
      library.type,
      true
    )

    ClientRemoval.maybe_remove_after_import(download)
  end
end
