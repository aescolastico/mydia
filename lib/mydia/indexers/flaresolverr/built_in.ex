defmodule Mydia.Indexers.FlareSolverr.BuiltIn do
  @moduledoc """
  Owns the optional bundled FlareSolverr process. Config reloads start or stop
  it; failures retry without taking Mydia down. External mode never spawns it.

  The launcher watches its stdin so a closed Port (including a BEAM crash)
  stops the browser tree. Only the launcher receives the listen port; Mydia's
  HTTP port, secrets and proxy environment are not inherited by the service.
  Browser output is discarded because it can contain indexer credentials.
  The existing FlareSolverr health check reports readiness to the admin UI.
  """

  use GenServer, shutdown: 15_000
  require Logger

  alias Mydia.Config.Broadcast

  defstruct [:runtime_fun, :executable, :port, :listen_port, :retry, retry_ms: 5_000]

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    Phoenix.PubSub.subscribe(Mydia.PubSub, Broadcast.topic())

    state = %__MODULE__{
      runtime_fun:
        Keyword.get(opts, :runtime_fun, fn -> Mydia.Settings.get_runtime_config().flaresolverr end),
      executable: Keyword.get(opts, :executable, "mydia-flaresolverr"),
      retry_ms: Keyword.get(opts, :retry_ms, 5_000)
    }

    {:ok, state, {:continue, :apply}}
  end

  @impl true
  def handle_continue(:apply, state), do: {:noreply, reconcile(state)}

  @impl true
  def handle_info({:runtime_config_reloaded, _config}, state),
    do: {:noreply, reconcile(state)}

  def handle_info({:retry, token}, %{retry: token} = state),
    do: {:noreply, reconcile(%{state | retry: nil})}

  def handle_info({port, {:exit_status, code}}, %{port: port} = state) do
    Logger.warning("Built-in FlareSolverr exited with status #{code}; retrying")
    {:noreply, schedule_retry(%{state | port: nil, listen_port: nil})}
  end

  def handle_info({:EXIT, port, _reason}, %{port: port} = state),
    do: {:noreply, schedule_retry(%{state | port: nil, listen_port: nil})}

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    stop_process(state)
    :ok
  end

  defp reconcile(state) do
    case state.runtime_fun.() do
      %{enabled: true, built_in: true, built_in_port: port} ->
        if state.port && state.listen_port == port do
          state
        else
          state |> stop_process() |> start_process(port)
        end

      _ ->
        stop_process(state)
    end
  end

  defp start_process(state, listen_port) do
    case System.find_executable(state.executable) do
      nil ->
        Logger.warning(
          "Built-in FlareSolverr launcher is unavailable; use the bundled Docker image"
        )

        schedule_retry(state)

      path ->
        port =
          Port.open({:spawn_executable, path}, [
            :binary,
            :exit_status,
            :stderr_to_stdout,
            :hide,
            env: child_env(listen_port)
          ])

        %{state | port: port, listen_port: listen_port, retry: nil}
    end
  rescue
    _error ->
      Logger.warning("Built-in FlareSolverr could not start; retrying")
      schedule_retry(state)
  end

  defp schedule_retry(%{retry: nil} = state) do
    token = make_ref()
    Process.send_after(self(), {:retry, token}, state.retry_ms)
    %{state | retry: token}
  end

  defp schedule_retry(state), do: state

  defp stop_process(%{port: nil} = state), do: %{state | retry: nil}

  defp stop_process(state) do
    # Let the launcher reap its children before reusing the listen port.
    Port.command(state.port, "stop\n")

    receive do
      {port, {:exit_status, _}} when port == state.port -> :ok
    after
      10_000 -> Port.close(state.port)
    end

    %{state | port: nil, listen_port: nil, retry: nil}
  rescue
    ArgumentError -> %{state | port: nil, listen_port: nil, retry: nil}
  end

  @doc false
  def child_env(port, parent_env \\ System.get_env()) do
    keep = ~w(PATH LANG LC_ALL TZ PORT)
    unset = for {key, _value} <- parent_env, key not in keep, do: {key, false}

    Mydia.BoundedCommand.port_env(unset ++ [{"PORT", to_string(port)}])
  end
end
