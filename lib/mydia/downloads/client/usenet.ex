defmodule Mydia.Downloads.Client.Usenet do
  @moduledoc "Adapter for Mydia's private native NZB engine."
  @behaviour Mydia.Downloads.Client
  alias Mydia.Downloads.Client.Error
  alias Mydia.Downloads.Structs.{Acquisition, DownloadStatus, ClientInfo, FileHints}
  @impl true
  def supported_protocols, do: [:nzb]
  @impl true
  def test_connection(config) do
    with {:ok, body} <- request(config, :get, "/health"),
         do: {:ok, ClientInfo.new(version: body["version"], api_version: "1")}
  end

  @impl true
  def add_torrent(config, input, opts \\ [])

  def add_torrent(config, {:file, content, :nzb}, opts),
    do: add_torrent(config, {:file, content}, opts)

  def add_torrent(config, {:file, content}, opts) when is_binary(content) do
    name = (opts[:title] || "Mydia release") |> String.replace(~r{[/\\]}, "_")
    payload = %{nzb: content, name: name, download_id: opts[:download_id]}

    with {:ok, %{"id" => id}} <- submit(config, payload),
         do: {:ok, id}
  end

  def add_torrent(_config, _input, _opts),
    do: {:error, Error.invalid_config("Expected NZB content from Mydia's indexer")}

  defp submit(config, payload) do
    case request(config, :post, "/downloads", json: payload) do
      {:error,
       %Error{
         details:
           %{"code" => "acquisition_conflict", "state" => "failed", "existing_id" => id} = details
       }} = conflict
      when is_binary(id) ->
        if Mydia.Downloads.Usenet.Recovery.untracked_acquisition?(
             id,
             details["owner_download_id"]
           ) do
          # The engine rechecks the exact conflicting job and its failed state
          # under its mutation lock. Keep the old files; the new UUID owns a
          # fresh workspace. Retry once, never recursively discard conflicts.
          request(config, :post, "/downloads", json: Map.put(payload, :replace_failed_id, id))
        else
          conflict
        end

      result ->
        result
    end
  end

  @impl true
  def get_status(config, id) do
    with {:ok, body} <- request(config, :get, path(id)), do: {:ok, decode(body)}
  end

  @doc "Fetches original filename hints without changing the engine's source paths."
  def file_hints(config, id) do
    with {:ok, body} <-
           request(config, :get, path(id) <> "/files",
             receive_timeout: 3_000,
             connect_options: [timeout: 1_000],
             redirect: false
           ) do
      FileHints.from_response(body)
    end
  end

  @doc "Looks up a native acquisition by its exact Mydia workspace owner."
  def acquisition_for_owner(config, owner) do
    path = "/owners/" <> URI.encode(to_string(owner), &URI.char_unreserved?/1)

    with {:ok, body} <-
           request(config, :get, path,
             receive_timeout: 3_000,
             connect_options: [timeout: 1_000],
             redirect: false
           ) do
      Acquisition.from_response(body)
    end
  end

  @impl true
  def list_torrents(config, _opts \\ []) do
    with {:ok, body} when is_list(body) <- request(config, :get, "/downloads"),
         do: {:ok, Enum.map(body, &decode/1)}
  end

  @impl true
  def pause_torrent(config, id), do: action(config, :post, path(id) <> "/pause")
  @impl true
  def resume_torrent(config, id), do: action(config, :post, path(id) <> "/resume")
  @impl true
  def remove_torrent(config, id, opts \\ []) do
    action(
      config,
      :delete,
      path(id) <> "?delete_files=#{Keyword.get(opts, :delete_files, false)}"
    )
  end

  @doc "Conditionally removes a terminal failure under the native API mutation lock."
  def remove_failed(config, id) do
    action(config, :delete, path(id) <> "?delete_files=true&only_failed=true")
  end

  defp action(config, method, path) do
    with {:ok, _} <- request(config, method, path), do: :ok
  end

  defp path(id), do: "/downloads/" <> URI.encode(to_string(id), &URI.char_unreserved?/1)

  defp request(config, method, path, opts \\ []) do
    options =
      [
        method: method,
        url: "http://127.0.0.1:#{config.port}#{path}",
        auth: {:bearer, Map.get(config, :api_key) || get_in(config, [:options, :api_key]) || ""},
        receive_timeout: 30_000,
        connect_options: [timeout: 3_000],
        retry: false
      ]
      |> Keyword.merge(opts)

    case Req.request(options) do
      {:ok, %{status: status, body: body}} when status in 200..299 ->
        {:ok, body}

      {:ok, %{status: 404}} ->
        {:error, Error.not_found("Download not found")}

      {:ok, %{status: status, body: %{"code" => code, "error" => message} = body}}
      when is_binary(code) and is_binary(message) ->
        details =
          body
          |> Map.take(["code", "existing_id", "owner_download_id", "state"])
          |> Map.put("status", status)

        {:error, Error.api_error(message, details)}

      {:ok, %{status: status}} ->
        # Framework errors can echo request content. Retain the HTTP status,
        # never an unstructured response that may contain an NZB password.
        {:error, Error.api_error("Native Usenet request failed (HTTP #{status})")}

      {:error, _} ->
        {:error, Error.connection_failed("Native Usenet client is starting or unavailable")}
    end
  end

  @doc false
  def decode(body) do
    state = parse_state(body["state"])

    DownloadStatus.new(
      id: body["id"],
      name: body["name"],
      state: state,
      processing_stage: body["stage"],
      stage_percent: body["stage_percent"],
      progress: if(state == :completed, do: 100.0, else: number(body, "progress") * 1.0),
      download_speed: number(body, "speed"),
      upload_speed: 0,
      downloaded: number(body, "downloaded"),
      uploaded: 0,
      size: number(body, "size"),
      ratio: 0.0,
      save_path: body["path"],
      files: if(state == :completed and is_binary(body["path"]), do: [body["path"]], else: nil),
      failure_detail: body["error"],
      added_at: timestamp(body["added_at"]),
      completed_at: timestamp(body["completed_at"])
    )
  end

  defp number(body, key), do: body[key] || 0
  defp parse_state("complete"), do: :completed
  defp parse_state("processing"), do: :checking
  defp parse_state("queued"), do: :queued
  defp parse_state("downloading"), do: :downloading
  defp parse_state("paused"), do: :paused
  defp parse_state("failed"), do: :error
  defp parse_state(_), do: :unknown

  defp timestamp(value) when is_integer(value), do: DateTime.from_unix!(value)
  defp timestamp(_), do: nil
end
