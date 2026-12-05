defmodule Mydia.Jobs.InterruptedJobReconciler do
  @moduledoc """
  Requeues Oban jobs left executing by the previous application process.

  This child starts after the import-specific reconcilers and before Oban.
  At that point no job can be executing in this process, so even a job that
  started seconds before a restart is safe to requeue. A time-based sweep
  after Oban starts cannot make that distinction for long media imports.
  """

  use GenServer

  require Logger

  alias Mydia.Jobs

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    {:ok, interrupted} = Jobs.reset_interrupted_jobs()
    {:ok, moved} = Jobs.move_pending_media_import_jobs()

    if interrupted > 0 or moved > 0,
      do: Logger.info("Recovered interrupted jobs", requeued: interrupted, imports_moved: moved)

    :ignore
  rescue
    error ->
      Logger.warning("Could not requeue interrupted jobs", error: Exception.message(error))
      :ignore
  end
end
