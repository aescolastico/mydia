defmodule Mydia.Jobs.UsenetCleanup do
  @moduledoc "Deletes untracked, terminally failed Usenet data independently of replacement searches."
  use Oban.Worker,
    queue: :default,
    max_attempts: 20,
    unique: [period: :infinity, fields: [:worker, :args], keys: [:client_id], states: :incomplete]

  alias Mydia.Downloads.{Client, Usenet}
  alias Mydia.Downloads.Client.Error
  @retry_seconds 60

  @impl true
  def perform(%Oban.Job{args: args}) do
    if Usenet.Recovery.untracked_acquisition?(args["client_id"], args["download_id"]) do
      remove_failed(args["client_id"])
    else
      :ok
    end
  end

  defp remove_failed(id) do
    case Usenet.client_configs() do
      [config] when config.enabled ->
        config = Mydia.Downloads.Queue.ClientSelection.config_to_map(config)

        case Client.Usenet.get_status(config, id) do
          {:ok, %{state: :error}} -> Client.Usenet.remove_failed(config, id)
          {:error, %Error{type: :not_found}} -> :ok
          {:ok, _} -> :ok
          _ -> wait_for_client()
        end

      _ ->
        wait_for_client()
    end
  end

  # Retry unavailable clients; a replacement search never gates failed-file cleanup.
  defp wait_for_client do
    {:snooze, @retry_seconds}
  end
end
