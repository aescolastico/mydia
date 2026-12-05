defmodule Mydia.Downloads.Usenet.Recovery do
  @moduledoc "Queues replacement searches and retains failed staging until a replacement is accepted."
  import Ecto.Query
  alias Mydia.Downloads.{Download, Queue, Usenet}
  alias Mydia.Repo

  @doc "Checks both the native job link and its workspace owner before replacing an orphan."
  def untracked_acquisition?(client_id, owner_id) when is_binary(client_id) do
    linked =
      from d in Download,
        where: d.download_client == ^Usenet.name() and d.download_client_id == ^client_id

    # A grab can have allocated its workspace but not yet saved the client ID.
    # That in-flight owner must also prevent another acquisition taking over.
    tracked =
      case Ecto.UUID.cast(owner_id) do
        {:ok, id} -> or_where(linked, [d], d.id == ^id)
        :error -> linked
      end

    not Repo.exists?(tracked)
  end

  def delete_failed(download) do
    if download.download_client == Usenet.name() do
      Repo.transaction(fn -> delete_and_schedule(download) end)
    else
      Mydia.Downloads.delete_download(download)
    end
  end

  defp delete_and_schedule(download) do
    search = Queue.replacement_search(download)
    if search, do: insert!(search)

    if download.media_item_id do
      insert!(
        Mydia.Jobs.UsenetCleanup.new(
          %{
            "client_id" => download.download_client_id,
            "download_id" => download.id,
            "media_item_id" => download.media_item_id,
            "episode_id" => download.episode_id,
            "since" => DateTime.to_iso8601(download.inserted_at)
          },
          schedule_in: 30
        )
      )
    end

    case Mydia.Downloads.delete_download(download) do
      {:ok, deleted} -> deleted
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  def replacement_queued?(args) do
    {:ok, since, _} = DateTime.from_iso8601(args["since"])

    query =
      from d in Download,
        where: d.media_item_id == ^args["media_item_id"] and d.id != ^args["download_id"],
        where: d.inserted_at >= ^since and not is_nil(d.download_client_id)

    query =
      if args["episode_id"],
        do: where(query, [d], d.episode_id == ^args["episode_id"]),
        else: query

    Repo.exists?(query)
  end

  defp insert!(job) do
    case Mydia.Jobs.insert(job) do
      {:ok, _} -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end
  end
end
