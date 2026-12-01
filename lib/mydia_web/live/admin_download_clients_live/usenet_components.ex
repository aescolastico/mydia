defmodule MydiaWeb.AdminDownloadClientsLive.UsenetComponents do
  @moduledoc false
  use MydiaWeb, :html
  alias Mydia.Config.Schema.BuiltInUsenet
  alias Mydia.Downloads.Usenet.Settings
  alias MydiaWeb.AdminDownloadClientsLive.BuiltInComponents, as: BuiltIn
  alias MydiaWeb.AdminDownloadClientsLive.BuiltInFieldComponents, as: Fields

  attr :enabled, :boolean, required: true
  attr :status, :atom, required: true
  attr :provider_count, :integer, default: 0

  def panel(assigns) do
    {tone, label} = engine_state(assigns.enabled, assigns.status)
    assigns = assign(assigns, tone: tone, label: label)

    ~H"""
    <section id="built-in-usenet" class="card bg-base-200 border border-base-300 mb-4">
      <div class="card-body gap-4 p-4">
        <div class="flex flex-wrap items-center gap-3">
          <div class="rounded-box bg-primary/10 text-primary p-2 shrink-0">
            <.icon name="hero-cloud-arrow-down" class="size-5 block" />
          </div>
          <h3 class="font-semibold">{gettext("Built-in Usenet client")}</h3>
          <BuiltIn.runtime_badge id="usenet-state-badge" tone={@tone} label={@label} />
          <div class="flex items-center gap-2 ml-auto">
            <button
              :if={!@enabled and !Settings.locked?(:enabled)}
              id="usenet-enable"
              type="button"
              phx-click="usenet_enable"
              class="btn btn-sm btn-primary"
            >
              <.icon name="hero-power" class="size-4" />{gettext("Enable")}
            </button>
            <button
              id="usenet-configure"
              type="button"
              phx-click="usenet_open"
              class="btn btn-sm border-base-content/20"
            >
              <.icon name="hero-cog-6-tooth" class="size-4" />{gettext("Configure")}
            </button>
          </div>
        </div>
        <div
          :if={@enabled}
          id="usenet-status"
          class="stats stats-vertical md:stats-horizontal md:auto-cols-fr w-full bg-base-100 border border-base-300"
        >
          <BuiltIn.stat_tile
            id="usenet-engine-state"
            icon="hero-cpu-chip"
            label={gettext("Engine")}
            tone={@tone}
            tile={engine_tile(@status)}
          />
          <BuiltIn.stat_tile
            id="usenet-provider-state"
            icon="hero-server-stack"
            label={gettext("Providers")}
            tone={:neutral}
            tile={{to_string(@provider_count), gettext("Verified TLS")}}
          />
        </div>
        <div :if={!@enabled} id="usenet-off-reason" role="status" class="alert alert-soft">
          <.icon name="hero-information-circle" class="size-5 shrink-0" />
          <span class="text-sm">{gettext(
            "Add your Usenet providers, test the connection, then enable."
          )}</span>
        </div>
      </div>
    </section>
    """
  end

  defp engine_state(false, _), do: {:neutral, gettext("Off")}
  defp engine_state(true, :ready), do: {:success, gettext("Running")}
  defp engine_state(true, :starting), do: {:warning, gettext("Starting")}
  defp engine_state(true, :stopping), do: {:warning, gettext("Stopping")}
  defp engine_state(true, _), do: {:error, gettext("Not running")}

  defp engine_tile(:tools_missing),
    do:
      {gettext("Not running"),
       gettext("The Usenet engine or repair and extraction tools are unavailable.")}

  defp engine_tile(status), do: {elem(engine_state(true, status), 1), nil}

  attr :passwords, :map, default: %{}
  attr :form, :any, required: true
  attr :sources, :map, required: true
  attr :busy, :boolean, default: false
  attr :test_result, :atom, default: nil

  def settings_modal(assigns) do
    ~H"""
    <.admin_modal
      id="usenet-settings"
      icon="hero-cloud-arrow-down"
      title={gettext("Built-in Usenet client")}
      subtitle={gettext("Usenet engine and provider settings")}
      on_close="usenet_close"
    >
      <.form for={@form} id="usenet-form" phx-change="usenet_validate" phx-submit="usenet_save">
        <fieldset disabled={@busy} class="space-y-4">
          <Fields.field_row
            field={:enabled}
            label={gettext("Run the built-in client")}
            sources={@sources}
            id_prefix="usenet"
            env_vars={BuiltInUsenet.env_vars()}
          >
            <Fields.choice
              form={@form}
              field={:enabled}
              locked?={Settings.locked?(:enabled)}
              label={gettext("Run the built-in client")}
              id_prefix="usenet"
              event="usenet_choose"
              options={[{"true", gettext("On")}, {"false", gettext("Off")}]}
            />
            <:hint>{gettext("Add and test your providers before turning the client on.")}</:hint>
          </Fields.field_row>
          <.common_field
            form={@form}
            sources={@sources}
            field={:download_path}
            label={gettext("Download path")}
          >
            <:hint>{gettext("Downloaded files stay here until library import succeeds.")}</:hint>
          </.common_field>
          <.common_field
            form={@form}
            sources={@sources}
            field={:min_free_space_gb}
            type="number"
            label={gettext("Keep free (GB)")}
          >
            <:hint>
              {gettext(
                "Grabs that would leave less than this free are refused, and downloads pause below it. 0 turns this off."
              )}
            </:hint>
          </.common_field>
          <.common_field
            form={@form}
            sources={@sources}
            field={:download_limit_kib}
            type="number"
            placeholder={gettext("Unlimited")}
            label={gettext("Download limit (KiB/s)")}
          />
          <div class="grid gap-4 sm:grid-cols-2">
            <.common_field
              form={@form}
              sources={@sources}
              field={:concurrent_downloads}
              type="number"
              label={gettext("Concurrent downloads")}
            />
            <.common_field
              form={@form}
              sources={@sources}
              field={:priority}
              type="number"
              label={gettext("Client priority")}
            />
          </div>
          <Fields.field_row
            field={:direct_unpack}
            label={gettext("DirectUnpack")}
            sources={@sources}
            id_prefix="usenet"
            env_vars={BuiltInUsenet.env_vars()}
          >
            <.input
              field={@form[:direct_unpack]}
              type="checkbox"
              label={gettext("Extract during download")}
              disabled={Settings.locked?(:direct_unpack)}
            />
            <:hint>{gettext("Import always waits for verification and extraction.")}</:hint>
          </Fields.field_row>
          <div class="space-y-4">
            <div class="flex justify-between items-center">
              <h3 class="font-medium flex items-center gap-2">
                {gettext("Providers")} <.config_source_badge source={@sources.providers} size="xs" />
              </h3>
              <button
                type="button"
                phx-click="usenet_add_provider"
                disabled={Settings.locked?(:providers)}
                class="btn btn-ghost btn-sm"
              >
                <.icon name="hero-plus" class="size-4" />{gettext("Add provider")}
              </button>
            </div>
            <p class="text-xs text-base-content/60">
              {gettext(
                "All connections use verified TLS. Lower priority numbers are tried first; higher numbers provide fallback for missing articles."
              )}
            </p>
            <fieldset disabled={Settings.locked?(:providers)}>
              <.inputs_for :let={provider} field={@form[:providers]}>
                <div class="rounded-xl border border-base-300 p-4 mb-3 space-y-3">
                  <input type="hidden" name={provider[:id].name} value={provider[:id].value} />
                  <div class="grid grid-cols-3 gap-3">
                    <div class="col-span-2">
                      <.input
                        field={provider[:host]}
                        label={gettext("Server hostname")}
                        placeholder="news.example.com"
                      />
                    </div>
                    <.input field={provider[:port]} type="number" label={gettext("TLS port")} />
                  </div>
                  <div class="grid grid-cols-2 gap-3">
                    <.input
                      field={provider[:username]}
                      label={gettext("Username")}
                      autocomplete="off"
                    />
                    <.input
                      field={provider[:password]}
                      type="password"
                      value={Map.get(@passwords, provider[:id].value, "")}
                      label={gettext("Password")}
                      placeholder={gettext("Leave blank to keep saved password")}
                      autocomplete="new-password"
                    />
                    <.input
                      field={provider[:connections]}
                      type="number"
                      label={gettext("Connections")}
                    />
                    <.input field={provider[:priority]} type="number" label={gettext("Priority")} />
                  </div>
                  <button
                    type="button"
                    phx-click="usenet_remove_provider"
                    phx-value-id={provider[:id].value}
                    class="btn btn-ghost btn-xs text-error"
                  >{gettext("Remove provider")}</button>
                </div>
              </.inputs_for>
            </fieldset>
            <button type="button" phx-click="usenet_test" class="btn btn-outline btn-sm">{gettext(
              "Test providers"
            )}</button>
            <span :if={@test_result == :ok} class="text-success text-sm ml-2">{gettext(
              "All provider connections passed"
            )}</span>
          </div>
          <.admin_modal_actions>
            <button type="button" phx-click="usenet_close" class="btn btn-ghost">{gettext("Cancel")}</button>
            <button type="submit" class="btn btn-primary" phx-disable-with={gettext("Saving...")}>{gettext(
              "Save"
            )}</button>
          </.admin_modal_actions>
        </fieldset>
        <p :if={@busy} class="text-sm mt-4 flex items-center gap-2">
          <span class="loading loading-spinner loading-xs"></span>{gettext(
            "Checking Usenet configuration…"
          )}
        </p>
      </.form>
    </.admin_modal>
    """
  end

  attr :form, Phoenix.HTML.Form, required: true
  attr :sources, :map, required: true
  attr :field, :atom, required: true
  attr :label, :string, required: true
  attr :type, :string, default: "text"
  attr :placeholder, :string, default: nil
  slot :hint

  defp common_field(assigns) do
    ~H"""
    <Fields.text_field
      form={@form}
      sources={@sources}
      field={@field}
      label={@label}
      type={@type}
      placeholder={@placeholder}
      id_prefix="usenet"
      env_vars={BuiltInUsenet.env_vars()}
    >
      <:hint :if={@hint != []}>{render_slot(@hint)}</:hint>
    </Fields.text_field>
    """
  end
end
