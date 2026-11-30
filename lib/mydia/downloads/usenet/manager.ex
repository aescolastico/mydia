defmodule Mydia.Downloads.Usenet.Manager do
  @moduledoc "Supervises the private Usenet process and follows layered config reloads."
  use GenServer
  alias Mydia.Downloads.Usenet
  defstruct [:port, :config, status: :disabled]
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def status do
    GenServer.call(__MODULE__, :status)
  catch
    :exit, _ -> :disabled
  end

  @impl true
  def init(_) do
    Process.flag(:trap_exit, true)
    Phoenix.PubSub.subscribe(Mydia.PubSub, Mydia.Config.Broadcast.topic())
    send(self(), :apply)
    {:ok, %__MODULE__{}}
  end

  @impl true
  def handle_call(:status, _, state), do: {:reply, state.status, state}
  @impl true
  def handle_info({:runtime_config_reloaded, _}, state) do
    send(self(), :apply)
    {:noreply, state}
  end

  def handle_info(:apply, state) do
    config = Usenet.config()

    cond do
      config == state.config and state.port != nil ->
        {:noreply, state}

      state.port != nil ->
        # EOF on stdin is the child's shutdown signal. Wait for exit before restart.
        Port.command(state.port, "shutdown\n")
        {:noreply, %{state | status: :stopping, config: nil}}

      not config.enabled ->
        {:noreply, %{state | config: config, status: :disabled}}

      true ->
        case Usenet.open(config) do
          {:ok, port, key} ->
            Usenet.put_key(key)
            Process.send_after(self(), :health, 500)
            {:noreply, %{state | port: port, config: config, status: :starting}}

          {:error, reason} ->
            Process.send_after(self(), :apply, 10_000)
            {:noreply, %{state | status: reason}}
        end
    end
  end

  def handle_info(:health, %{port: port} = state) when not is_nil(port) do
    config = %{
      host: "127.0.0.1",
      port: state.config && state.config.api_port,
      api_key: Usenet.key()
    }

    if state.status == :stopping do
      {:noreply, state}
    else
      status =
        case Mydia.Downloads.Client.Usenet.test_connection(config) do
          {:ok, _} -> :ready
          _ -> :starting
        end

      Process.send_after(self(), :health, 5_000)
      Phoenix.PubSub.broadcast(Mydia.PubSub, "usenet:status", {:usenet_status, status})
      {:noreply, %{state | status: status}}
    end
  end

  def handle_info({port, {:exit_status, _}}, %{port: port} = state) do
    Process.send_after(self(), :apply, 1_000)
    {:noreply, %{state | port: nil, status: :starting}}
  end

  # Native diagnostics can include provider details; never forward them to logs/UI.
  def handle_info({_port, {:data, _}}, state), do: {:noreply, state}
  def handle_info(_, state), do: {:noreply, state}
  @impl true
  def terminate(_, %{port: port}) when is_port(port), do: Port.close(port)
  def terminate(_, _), do: :ok
end
