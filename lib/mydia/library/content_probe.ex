defmodule Mydia.Library.ContentProbe do
  @moduledoc """
  Identifies media from container headers, including files with missing or
  misleading extensions. The same bounded probe supplies automatic import
  hints and the diagnostic verdict shown for a rejected file.
  """

  require Logger
  alias Mydia.Library.Structs.ContentProbeResult

  @timeout_ms 10_000
  @output_limit 1_048_576
  @invalid_data_code -1_094_995_529

  @type verdict :: %{required(String.t()) => String.t()}
  @type failure ::
          :ffprobe_not_found
          | :file_not_found
          | :probe_failed
          | :probe_timeout
          | :probe_output_too_large
          | :invalid_probe
          | {:not_media, String.t()}

  @doc "Returns a persistable media/not_media/unknown diagnostic verdict."
  @spec probe(String.t()) :: verdict()
  def probe(path) when is_binary(path) do
    case inspect_file(path) do
      {:ok, result} -> verdict("media", summarize(result))
      {:error, {:not_media, detail}} -> verdict("not_media", detail)
      {:error, reason} -> verdict("unknown", error_detail(reason))
    end
  end

  @doc """
  Reads technical and optional identity metadata without relying on a filename.

  Success does not establish an episode identity or guarantee a complete file.
  Importers must require `video?` and a supported `extension`, and validate
  embedded identity against the download. Audio-only files remain media for
  diagnostics but are not valid video-import candidates.
  """
  @spec inspect_file(String.t()) :: {:ok, ContentProbeResult.t()} | {:error, failure()}
  def inspect_file(path) when is_binary(path) do
    with {:file, true} <- {:file, File.regular?(path)},
         {:ok, ffprobe} <- executable() do
      run_isolated(ffprobe, Path.expand(path))
    else
      {:file, false} -> {:error, :file_not_found}
      {:error, _} = error -> error
    end
  end

  defp executable do
    path = Application.get_env(:mydia, :ffprobe_path) || System.find_executable("ffprobe")

    if is_binary(path) and File.regular?(path),
      do: {:ok, path},
      else: {:error, :ffprobe_not_found}
  end

  # Port exits must not change the caller's exit semantics. A monitored worker
  # owns the port and traps only its own exits; it also monitors the caller so
  # cancellation terminates ffprobe instead of letting it run until the deadline.
  defp run_isolated(ffprobe, path) do
    caller = self()
    request = make_ref()

    {worker, monitor} =
      spawn_monitor(fn ->
        Process.flag(:trap_exit, true)
        caller_monitor = Process.monitor(caller)
        result = run(ffprobe, path, caller_monitor)
        Process.demonitor(caller_monitor, [:flush])
        send(caller, {request, result})
      end)

    receive do
      {^request, result} ->
        Process.demonitor(monitor, [:flush])
        result

      {:DOWN, ^monitor, :process, ^worker, _reason} ->
        {:error, :probe_failed}
    end
  end

  # Own the port so timeouts terminate the OS process, not just an Elixir task
  # waiting for it. The deadline is absolute even if a process keeps writing.
  defp run(ffprobe, path, caller_monitor) do
    args = [
      "-v",
      "quiet",
      "-protocol_whitelist",
      "file",
      "-probesize",
      "5242880",
      "-analyzeduration",
      "5000000",
      "-show_error",
      "-show_entries",
      "format=format_name,duration:format_tags:stream=codec_type,codec_name:stream_disposition=attached_pic,timed_thumbnails",
      "-of",
      "json",
      path
    ]

    try do
      port =
        Port.open({:spawn_executable, ffprobe}, [
          :binary,
          :exit_status,
          :hide,
          :stderr_to_stdout,
          args: args
        ])

      deadline = System.monotonic_time(:millisecond) + timeout_ms()
      collect(port, port_os_pid(port), [], 0, deadline, caller_monitor)
    rescue
      exception ->
        Logger.warning("Content probe raised: #{Exception.message(exception)}")
        {:error, :probe_failed}
    end
  end

  defp timeout_ms do
    case Application.get_env(:mydia, :content_probe_timeout_ms, @timeout_ms) do
      timeout when is_integer(timeout) and timeout > 0 -> timeout
      _ -> @timeout_ms
    end
  end

  defp port_os_pid(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} -> pid
      nil -> nil
    end
  end

  defp collect(port, os_pid, chunks, size, deadline, caller_monitor) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    if remaining == 0 do
      kill_and_close(port, os_pid)
      {:error, :probe_timeout}
    else
      receive do
        {^port, {:data, chunk}} when size + byte_size(chunk) <= @output_limit ->
          collect(
            port,
            os_pid,
            [chunk | chunks],
            size + byte_size(chunk),
            deadline,
            caller_monitor
          )

        {^port, {:data, _chunk}} ->
          kill_and_close(port, os_pid)
          {:error, :probe_output_too_large}

        {^port, {:exit_status, code}} ->
          flush_port_messages(port)
          decode(chunks, code)

        {:EXIT, ^port, :normal} ->
          collect(port, os_pid, chunks, size, deadline, caller_monitor)

        {:EXIT, ^port, _reason} ->
          kill_and_close(port, os_pid)
          {:error, :probe_failed}

        {:DOWN, ^caller_monitor, :process, _caller, _reason} ->
          kill_and_close(port, os_pid)
          {:error, :probe_failed}
      after
        remaining ->
          kill_and_close(port, os_pid)
          {:error, :probe_timeout}
      end
    end
  end

  defp decode(chunks, code) do
    with {:ok, data} <- chunks |> Enum.reverse() |> IO.iodata_to_binary() |> Jason.decode() do
      case {code, data} do
        {_, %{"error" => %{"code" => @invalid_data_code}}} ->
          {:error, {:not_media, "invalid data"}}

        {0, data} ->
          ContentProbeResult.from_probe(data)

        _ ->
          {:error, :probe_failed}
      end
    else
      {:error, _} -> {:error, :invalid_probe}
    end
  end

  # Closing a port alone only detaches stdio; ffprobe can keep reading the file.
  defp kill_and_close(port, os_pid) do
    send_kill(os_pid)
    close_port(port)
    flush_port_messages(port)
  end

  defp send_kill(nil), do: :ok

  defp send_kill(os_pid) do
    System.cmd("kill", ["-KILL", to_string(os_pid)], stderr_to_stdout: true)
    :ok
  rescue
    exception ->
      Logger.warning(
        "Content probe could not kill ffprobe process #{os_pid}: #{Exception.message(exception)}"
      )

      :ok
  end

  defp close_port(port) do
    Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  defp flush_port_messages(port) do
    receive do
      {^port, _} -> flush_port_messages(port)
      {:EXIT, ^port, _} -> flush_port_messages(port)
    after
      0 -> :ok
    end
  end

  defp summarize(result) do
    [result.container, format_duration(result.duration), result.codec]
    |> Enum.reject(&(is_nil(&1) or &1 == ""))
    |> Enum.join(", ")
  end

  defp format_duration(nil), do: nil

  defp format_duration(seconds) do
    total = trunc(seconds)
    "#{div(total, 60)}:#{String.pad_leading("#{rem(total, 60)}", 2, "0")}"
  end

  defp error_detail(:ffprobe_not_found), do: "ffprobe not installed"
  defp error_detail(:file_not_found), do: "file not found"
  defp error_detail(:probe_timeout), do: "probe timed out"
  defp error_detail(:probe_output_too_large), do: "probe output too large"
  defp error_detail(:invalid_probe), do: "invalid probe output"
  defp error_detail(_reason), do: "probe failed"

  defp verdict(status, detail), do: %{"status" => status, "detail" => detail}
end
