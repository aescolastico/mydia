defmodule Mydia.Downloads.Usenet do
  @moduledoc "Runtime facade for the native Usenet client."
  alias Mydia.Settings.{DownloadClientConfig, RuntimeConfig}
  def name, do: "Built-in Usenet"

  def config do
    Map.get(Mydia.Settings.get_runtime_config(), :built_in_usenet) ||
      %Mydia.Config.Schema.BuiltInUsenet{}
  end

  def key do
    :persistent_term.get({__MODULE__, :key}, nil)
  end

  def put_key(key), do: :persistent_term.put({__MODULE__, :key}, key)

  def client_configs do
    section = config()

    if section.enabled or section.providers != [] do
      [
        %DownloadClientConfig{
          id: RuntimeConfig.build_runtime_id(:download_client, name()),
          name: name(),
          type: :usenet,
          enabled: section.enabled,
          priority: section.priority,
          host: "127.0.0.1",
          port: section.api_port,
          use_ssl: false,
          api_key: key(),
          download_directory: section.download_path,
          connection_settings: %{"managed" => true},
          remove_completed: true
        }
      ]
    else
      []
    end
  end

  def executable, do: System.find_executable("mydia_usenet")

  def engine_config(section, key) do
    %{
      state_dir: section.state_path,
      staging_dir: section.download_path,
      api_port: section.api_port,
      api_key: key,
      providers: section.providers,
      par2_path: System.find_executable("par2") || "/usr/bin/par2",
      max_concurrent_downloads: section.concurrent_downloads,
      speed_limit_bps: section.download_limit_kib && section.download_limit_kib * 1024,
      min_free_space_bytes: section.min_free_space_gb * 1_000_000_000,
      direct_unpack: section.direct_unpack
    }
  end

  def open(section, args \\ []) do
    with executable when is_binary(executable) <- executable(),
         par2 when is_binary(par2) <- System.find_executable("par2"),
         archive when is_binary(archive) <- System.find_executable("7z") do
      key = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

      port =
        Port.open({:spawn_executable, executable}, [
          :binary,
          :exit_status,
          :use_stdio,
          :stderr_to_stdout,
          args: args
        ])

      Port.command(port, Jason.encode!(engine_config(section, key)) <> "\n")
      {:ok, port, key}
    else
      _ -> {:error, :tools_missing}
    end
  end

  def test_providers(section) do
    with false <- section.providers == [], {:ok, port, _key} <- open(section, ["--test"]) do
      await_test(
        port,
        "",
        System.monotonic_time(:millisecond) + 20_000 * length(section.providers)
      )
    else
      _ -> {:error, :unavailable}
    end
  end

  defp await_test(port, output, deadline) do
    receive do
      {^port, {:data, data}} ->
        await_test(port, String.slice(output <> data, -65536, 65536), deadline)

      {^port, {:exit_status, 0}} ->
        case Jason.decode(output) do
          {:ok, %{"ok" => true}} -> :ok
          _ -> {:error, :connection_failed}
        end

      {^port, {:exit_status, _}} ->
        {:error, :connection_failed}
    after
      max(deadline - System.monotonic_time(:millisecond), 0) ->
        Port.close(port)
        {:error, :timeout}
    end
  end
end
