defmodule Mydia.Downloads.FailedGrabRetention do
  @moduledoc "Compacts superseded, finished NZB fetch attempts without touching client jobs or files."
  alias Mydia.Downloads.{Download, History}
  alias Mydia.{Events, Repo}

  @doc "Called with locked failures inside the recovery transaction; keeps the newest source evidence."
  def compact(downloads, now) do
    downloads
    |> Enum.group_by(&source_key/1)
    |> Enum.flat_map(fn
      {nil, rows} -> rows
      {_key, rows} -> compact_source(rows, now)
    end)
  end

  defp source_key(%Download{} = download) do
    metadata = download.metadata || %{}
    guid = metadata["guid"]

    if metadata["download_protocol"] == "nzb" and is_binary(guid) and guid != "" and
         is_nil(download.download_client) and is_nil(download.download_client_id) and
         is_nil(download.workspace_path) and is_nil(download.completed_at) do
      {download.media_item_id, download.episode_id, metadata["season_number"], download.indexer,
       guid}
    end
  end

  defp compact_source(rows, now) do
    [latest | older] =
      Enum.sort_by(rows, &{DateTime.to_unix(&1.inserted_at, :microsecond), &1.id}, :desc)

    [latest | Enum.reject(older, &retire_finished(&1, now))]
  end

  defp retire_finished(download, now) do
    marker = (download.metadata || %{})["failure_recovery"] || %{}

    with %{"job_id" => job_id, "suppress_until" => until} <- marker,
         true <- is_integer(job_id) and is_binary(until),
         {:ok, deadline, _} <- DateTime.from_iso8601(until),
         true <- DateTime.compare(now, deadline) != :lt,
         %{state: state} when state in ["completed", "cancelled", "discarded"] <-
           Repo.get(Oban.Job, job_id) do
      archive!(download)
      true
    else
      _ -> false
    end
  end

  defp archive!(download) do
    attrs = %{
      category: "downloads",
      type: "download.failed",
      actor_type: :system,
      actor_id: "failure_recovery",
      resource_type: "media_item",
      resource_id: download.media_item_id,
      severity: "warning",
      metadata: %{
        "title" => download.title,
        "download_id" => download.id,
        "error_message" => download.error_message,
        "retired_reason" => "superseded_fetch_attempt"
      }
    }

    with {:ok, _} <- Events.create_event(attrs),
         {:ok, _} <- History.delete_download(download) do
      :ok
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end
end
