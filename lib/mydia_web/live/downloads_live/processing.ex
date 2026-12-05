defmodule MydiaWeb.DownloadsLive.Processing do
  @moduledoc "Shared import activity and durable detail history."
  use MydiaWeb, :html
  import MydiaWeb.DownloadsLive.Format
  import MydiaWeb.Formatters, only: [format_file_size: 1]
  alias Mydia.Downloads.Structs.ImportProgress

  attr :download, :map, required: true
  attr :display, Mydia.TimeDisplay, required: true
  attr :details, :boolean, default: false

  def summary(assigns) do
    assigns =
      assign(
        assigns,
        :progress,
        ImportProgress.from_map(Map.get(assigns.download, :processing_progress))
      )

    ~H"""
    <div
      :if={@download.processing_stage || @download.cleanup_error}
      class="mt-2 space-y-1 text-xs"
      id={"processing-#{@download.id}-#{@details}"}
    >
      <p :if={@progress.measurable} class="text-base-content/70 tabular-nums">
        {gettext("%{done} of %{total} files",
          done: @progress.completed_files,
          total: @progress.total_files
        )}
        <span :if={@progress.total_bytes > 0}>
          · {format_file_size(@progress.completed_bytes + @progress.current_bytes)} / {format_file_size(
            @progress.total_bytes
          )}
        </span>
      </p>
      <p :if={@progress.current_file} class="truncate" title={@progress.current_file}>
        {@progress.current_file}
      </p>
      <p :if={@download.cleanup_error} class="text-warning break-words">
        {gettext("Imported; cleanup needs attention: %{error}", error: @download.cleanup_error)}
      </p>
      <p :if={@download.processing_error} class="text-error break-words">
        {@download.processing_error}
      </p>
      <p :if={@download.import_next_retry_at} class="text-warning">
        {gettext("Next retry: %{time}",
          time: format_relative_time(@download.import_next_retry_at, @display)
        )}
      </p>
      <p
        :if={@download.processing_updated_at && @download.processing_state != "complete"}
        class="text-base-content/60"
      >
        {gettext("Last activity: %{time}",
          time: format_relative_time(@download.processing_updated_at, @display)
        )}
      </p>
      <.button
        :if={
          @download.processing_stage == "importing" &&
            @download.processing_state in ["blocked", "retrying"]
        }
        class="btn btn-xs btn-ghost"
        phx-click="retry_import"
        phx-value-id={@download.id}
      >
        {gettext("Retry import")}
      </.button>
      <div :if={@details} class="space-y-3 pt-2">
        <p :if={@download.workspace_path} class="break-all text-base-content/60">
          {@download.workspace_path}
        </p>
        <ul class="space-y-1">
          <li :for={file <- @download.import_files || []} class="flex justify-between gap-3">
            <span class="truncate" title={file.source_path}>{Path.basename(file.source_path)}</span>
            <span class={
              if file.state in ["blocked", "failed"], do: "text-error", else: "text-base-content/60"
            }>{file.state}</span>
          </li>
        </ul>
        <ol class="space-y-1 text-base-content/60">
          <li :for={event <- @download.stage_events || []}>
            {String.replace(event.stage, "_", " ")} · {event.state} · {format_relative_time(
              event.inserted_at,
              @display
            )}
          </li>
        </ol>
      </div>
    </div>
    """
  end
end
