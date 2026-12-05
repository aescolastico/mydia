defmodule Mydia.Downloads.AcquisitionOwnership do
  @moduledoc "Reconciles native acceptance when a failed grab never persisted its client ID."

  import Ecto.Query

  alias Mydia.Downloads.{Client, Download, Lifecycle, Usenet}
  alias Mydia.Downloads.Structs.Acquisition
  alias Mydia.Repo

  @doc "Looks up uncertain native owners before the caller starts its database transaction."
  def lookup(downloads) do
    downloads
    |> Enum.filter(&uncertain_native?/1)
    |> Map.new(fn download ->
      {download.id, {download.workspace_path, fetch(download.id)}}
    end)
  end

  @doc "Applies lookups to locked current rows; returns remaining failures and verified absent owners."
  def reconcile(downloads, lookups) do
    {remaining, absent} =
      Enum.reduce(downloads, {[], MapSet.new()}, &reconcile_download(&1, &2, lookups))

    {Enum.reverse(remaining), absent}
  end

  defp reconcile_download(download, {remaining, absent}, lookups) do
    workspace = download.workspace_path
    lookup = if uncertain_native?(download), do: Map.get(lookups, download.id)

    case lookup do
      {^workspace, {:ok, nil}} ->
        {[download | remaining], MapSet.put(absent, download.id)}

      {^workspace, {:ok, %Acquisition{workspace_path: ^workspace} = acquisition}} ->
        case attach(download, acquisition) do
          {:ok, _updated} -> {remaining, absent}
          _ -> {[download | remaining], absent}
        end

      _ ->
        {[download | remaining], absent}
    end
  end

  defp uncertain_native?(download) do
    protocol = (download.metadata || %{})["download_protocol"]

    is_nil(download.completed_at) and is_nil(download.download_client_id) and
      not is_nil(download.error_message) and is_binary(download.workspace_path) and
      download.workspace_path != "" and
      (download.download_client == Usenet.name() or
         (is_nil(download.download_client) and protocol in ["nzb", :nzb]))
  end

  defp fetch(owner) do
    case Usenet.client_configs() do
      [config] -> Client.Usenet.acquisition_for_owner(config, owner)
      _ -> {:error, :unavailable}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  defp attach(download, acquisition) do
    if tracked_by_another_download?(download, acquisition) do
      {:error, :already_tracked}
    else
      claim_and_restore(download, acquisition)
    end
  end

  defp tracked_by_another_download?(download, acquisition) do
    client = Usenet.name()

    Repo.exists?(
      from d in Download,
        where: d.download_client == ^client and d.download_client_id == ^acquisition.id,
        where: d.id != ^download.id
    )
  end

  defp claim_and_restore(download, acquisition) do
    # Another target may claim the same client ID after the check above. The
    # uniqueness write gets its own savepoint so that race leaves both rows
    # intact without aborting the surrounding recovery transaction.
    claim =
      Download.changeset(download, %{
        download_client: Usenet.name(),
        download_client_id: acquisition.id
      })

    with {:ok, claimed} <- Repo.update(claim, mode: :savepoint) do
      restore(claimed, acquisition)
    end
  end

  defp restore(download, acquisition) do
    metadata =
      Map.put(download.metadata || %{}, "acquisition_recovered", %{
        "client_id" => acquisition.id,
        "state" => acquisition.state,
        "previous_error" => download.error_message
      })

    state = if acquisition.state in ["queued", "paused"], do: "queued", else: "running"

    Lifecycle.transition(download.id, "downloading", state, %{
      error_message: nil,
      processing_error: nil,
      metadata: metadata
    })
  end
end
