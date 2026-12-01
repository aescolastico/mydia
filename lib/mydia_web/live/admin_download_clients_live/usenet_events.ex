defmodule MydiaWeb.AdminDownloadClientsLive.UsenetEvents do
  @moduledoc false
  import Phoenix.Component
  import Phoenix.LiveView
  use Gettext, backend: MydiaWeb.Gettext
  alias Mydia.Downloads.Usenet
  alias Mydia.Downloads.Usenet.Settings

  def events,
    do:
      ~w(usenet_open usenet_enable usenet_close usenet_choose usenet_validate usenet_add_provider usenet_remove_provider usenet_save usenet_test)

  def mount(socket) do
    if connected?(socket), do: Phoenix.PubSub.subscribe(Mydia.PubSub, "usenet:status")
    refresh(socket)
  end

  defp refresh(socket) do
    socket
    |> assign(:usenet_open, false)
    |> assign(:usenet_busy, false)
    |> assign(:usenet_enabled, Usenet.config().enabled)
    |> assign(:usenet_provider_count, length(Usenet.config().providers))
    |> assign(:usenet_status, Usenet.Manager.status())
    |> assign(:usenet_test_result, nil)
  end

  def handle_event("usenet_open", _, socket) do
    socket
    |> assign(:usenet_open, true)
    |> assign(:usenet_sources, Settings.sources())
    |> assign(:usenet_params, %{})
    |> form(%{})
  end

  def handle_event("usenet_enable", _, socket) do
    form(handle_event("usenet_open", %{}, socket), %{"enabled" => "true"})
  end

  def handle_event("usenet_close", _, socket), do: assign(socket, :usenet_open, false)

  def handle_event("usenet_validate", %{"usenet" => params}, socket),
    do: form(socket, Map.merge(socket.assigns.usenet_params, params))

  def handle_event("usenet_choose", %{"enabled" => value}, socket)
      when value in ["true", "false"] do
    form(socket, Map.put(socket.assigns.usenet_params, "enabled", value))
  end

  def handle_event("usenet_add_provider", _, socket) do
    providers =
      providers(socket) ++
        [
          %{
            "id" => Ecto.UUID.generate(),
            "host" => "",
            "port" => "563",
            "connections" => "10",
            "priority" => "0"
          }
        ]

    form(socket, Map.put(socket.assigns.usenet_params, "providers", providers))
  end

  def handle_event("usenet_remove_provider", %{"id" => id}, socket) do
    providers = Enum.reject(providers(socket), &(&1["id"] == id))
    form(socket, Map.put(socket.assigns.usenet_params, "providers", providers))
  end

  def handle_event("usenet_test", _, socket) do
    cs = Settings.changeset(socket.assigns.usenet_params)

    case Ecto.Changeset.apply_action(cs, :update) do
      {:ok, section} ->
        socket
        |> assign(:usenet_busy, true)
        |> assign(:usenet_test_result, nil)
        |> start_async(:usenet_test, fn -> Usenet.test_providers(section) end)

      {:error, cs} ->
        assign(socket, :usenet_form, to_form(cs, as: :usenet))
    end
  end

  def handle_event("usenet_save", %{"usenet" => params}, socket) do
    params = Map.merge(socket.assigns.usenet_params, params)

    socket
    |> form(params)
    |> assign(:usenet_busy, true)
    |> start_async(:usenet_save, fn -> Settings.save(params) end)
  end

  def finished(socket, :usenet_test, {:ok, :ok}) do
    socket |> assign(:usenet_busy, false) |> assign(:usenet_test_result, :ok)
  end

  def finished(socket, :usenet_save, {:ok, {:ok, :ok}}) do
    socket |> refresh() |> put_flash(:info, gettext("Usenet settings saved"))
  end

  def finished(socket, _action, {:ok, {:error, %Ecto.Changeset{} = cs}}) do
    socket |> assign(:usenet_busy, false) |> assign(:usenet_form, to_form(cs, as: :usenet))
  end

  def finished(socket, _, _) do
    socket
    |> assign(:usenet_busy, false)
    |> assign(:usenet_test_result, :error)
    |> put_flash(
      :error,
      gettext(
        "Usenet setup could not complete. Check provider credentials, TLS connectivity and the installed download tools."
      )
    )
  end

  defp form(socket, params) do
    socket
    |> assign(:usenet_params, params)
    |> assign(:usenet_passwords, typed_passwords(params))
    |> assign(:usenet_form, to_form(Settings.changeset(params), as: :usenet))
  end

  defp typed_passwords(params) do
    providers = Map.get(params, "providers", [])
    providers = if is_map(providers), do: Map.values(providers), else: providers
    Map.new(providers, &{&1["id"], &1["password"] || ""})
  end

  defp providers(socket) do
    Settings.changeset(socket.assigns.usenet_params)
    |> Ecto.Changeset.get_field(:providers)
    |> Enum.map(fn provider ->
      provider
      |> Jason.encode!()
      |> Jason.decode!()
      |> Map.put(
        "password",
        Map.get(typed_passwords(socket.assigns.usenet_params), provider.id, "")
      )
    end)
  end
end
