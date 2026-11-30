defmodule Mydia.Jobs.UsenetCleanup do
  @moduledoc "Deletes terminally failed Usenet data only after a replacement has been queued."
  use Oban.Worker,
    queue: :default,
    max_attempts: 20,
    unique: [period: :infinity, fields: [:worker, :args], keys: [:client_id], states: :incomplete]

  alias Mydia.Downloads.{Client, Usenet}
  alias Mydia.Downloads.Client.Error
  @retry_seconds 60

  @impl true
  def perform(%Oban.Job{args: args}) do
    if Usenet.Recovery.replacement_queued?(args) do
      remove_failed(args["client_id"])
    else
      wait_for_replacement()
    end
  end

  defp remove_failed(id) do
    case Usenet.client_configs() do
      [config] when config.enabled ->
        config = Mydia.Downloads.Queue.ClientSelection.config_to_map(config)

        case Client.Usenet.get_status(config, id) do
          {:ok, %{state: :error}} -> Client.Usenet.remove_torrent(config, id, delete_files: true)
          {:error, %Error{type: :not_found}} -> :ok
          {:ok, _} -> :ok
          _ -> wait_for_replacement()
        end

      _ ->
        wait_for_replacement()
    end
  end

  # Wait on durable replacement/client state, never the Oban attempt number.
  defp wait_for_replacement do
    {:snooze, @retry_seconds}
  end
end
