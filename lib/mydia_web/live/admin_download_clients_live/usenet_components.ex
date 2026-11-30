defmodule MydiaWeb.AdminDownloadClientsLive.UsenetComponents do
  @moduledoc false
  use MydiaWeb, :html
  alias Mydia.Downloads.Usenet.Settings
  attr :enabled, :boolean, required: true
  attr :status, :atom, required: true

  def panel(assigns) do
    ~H"""
    <section id="built-in-usenet" class="card bg-base-200 border border-base-300 mb-4">
      <div class="card-body gap-4 p-4">
        <div class="flex flex-wrap items-center gap-3">
          <div class="rounded-box bg-primary/10 text-primary p-2 shrink-0">
            <.icon name="hero-cloud-arrow-down" class="size-5 block" />
          </div>
          <h3 class="font-semibold">{gettext("Built-in Usenet")}</h3>
          <span class={[
            "badge badge-sm badge-soft",
            if(@enabled, do: "badge-primary", else: "badge-ghost")
          ]}>
            {if @enabled, do: gettext("Enabled"), else: gettext("Disabled")}
          </span>
          <button
            type="button"
            phx-click="usenet_open"
            class="btn btn-sm border-base-content/20 ml-auto"
          >
            <.icon name="hero-cog-6-tooth" class="size-4" />{gettext("Configure")}
          </button>
        </div>
        <div role="status" class="alert alert-soft">
          <.icon name="hero-information-circle" class="size-5 shrink-0" />
          <span class="text-sm">{status_message(@enabled, @status)}</span>
        </div>
      </div>
    </section>
    """
  end

  defp status_message(false, _),
    do: gettext("Add your Usenet providers, test the connection, then enable.")

  defp status_message(true, :ready),
    do: gettext("Ready to download, repair and extract NZB releases for library import.")

  defp status_message(true, :tools_missing),
    do: gettext("The Usenet engine or repair and extraction tools are unavailable.")

  defp status_message(true, _), do: gettext("Starting or awaiting provider connection")

  attr :passwords, :map, default: %{}
  attr :form, :any, required: true
  attr :busy, :boolean, default: false
  attr :test_result, :atom, default: nil

  def settings_modal(assigns) do
    ~H"""
    <.admin_modal
      id="usenet-settings"
      icon="hero-cloud-arrow-down"
      title={gettext("Built-in Usenet")}
      subtitle={
        gettext(
          "Mydia chooses releases and handles library import. All provider connections use verified TLS."
        )
      }
      on_close="usenet_close"
    >
      <.form for={@form} id="usenet-form" phx-change="usenet_validate" phx-submit="usenet_save">
        <fieldset disabled={@busy} class="space-y-5">
          <.input
            field={@form[:enabled]}
            type="checkbox"
            label={gettext("Enable Usenet downloads")}
            disabled={Settings.locked?(:enabled)}
          />
          <div class="space-y-4">
            <div class="flex justify-between items-center">
              <h3 class="font-medium">{gettext("Providers")}</h3>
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
                "Lower priority numbers are tried first. Higher numbers provide fallback for missing articles."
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
          <div class="divider">{gettext("Download settings")}</div>
          <div class="grid grid-cols-2 gap-3">
            <.input
              field={@form[:concurrent_downloads]}
              type="number"
              label={gettext("Concurrent downloads")}
              disabled={Settings.locked?(:concurrent_downloads)}
            />
            <.input
              field={@form[:download_limit_kib]}
              type="number"
              label={gettext("Speed limit (KiB/s)")}
              placeholder={gettext("Unlimited")}
              disabled={Settings.locked?(:download_limit_kib)}
            />
            <.input
              field={@form[:min_free_space_gb]}
              type="number"
              label={gettext("Keep free (GB)")}
              disabled={Settings.locked?(:min_free_space_gb)}
            />
            <.input
              field={@form[:priority]}
              type="number"
              label={gettext("Client priority")}
              disabled={Settings.locked?(:priority)}
            />
          </div>
          <.input
            field={@form[:download_path]}
            label={gettext("Download staging directory")}
            disabled={Settings.locked?(:download_path)}
          />
          <.input
            field={@form[:state_path]}
            label={gettext("Persistent state directory")}
            disabled={Settings.locked?(:state_path)}
          />
          <.input
            field={@form[:direct_unpack]}
            type="checkbox"
            label={gettext("Extract during download (DirectUnpack)")}
            disabled={Settings.locked?(:direct_unpack)}
          />
          <p class="text-xs text-base-content/60">
            {gettext(
              "Import always waits for verification and extraction. Download files are cleaned up after a successful library import."
            )}
          </p>
          <p
            :if={
              Enum.any?(Mydia.Config.Schema.BuiltInUsenet.env_vars(), fn {field, _} ->
                Settings.locked?(field)
              end)
            }
            class="text-xs text-base-content/60"
          >
            {gettext("Some settings are managed by environment variables and cannot be changed here.")}
          </p>
          <.admin_modal_actions>
            <button type="button" phx-click="usenet_close" class="btn btn-ghost">{gettext("Cancel")}</button>
            <button type="submit" class="btn btn-primary" phx-disable-with={gettext("Saving…")}>{gettext(
              "Save settings"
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
end
