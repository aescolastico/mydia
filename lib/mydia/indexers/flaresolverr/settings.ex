defmodule Mydia.Indexers.FlareSolverr.Settings do
  @moduledoc """
  Layered values, validation and persistence for the FlareSolverr admin form.
  Values come from runtime config; database rows only label their source.
  """

  alias Mydia.Settings

  @specs [
    {:enabled, "FLARESOLVERR_ENABLED", "flaresolverr.enabled", :boolean},
    {:built_in, "FLARESOLVERR_BUILT_IN", "flaresolverr.built_in", :boolean},
    {:built_in_port, "FLARESOLVERR_BUILT_IN_PORT", "flaresolverr.built_in_port", :integer},
    {:url, "FLARESOLVERR_URL", "flaresolverr.url", :string},
    {:timeout, "FLARESOLVERR_TIMEOUT", "flaresolverr.timeout", :integer},
    {:max_timeout, "FLARESOLVERR_MAX_TIMEOUT", "flaresolverr.max_timeout", :integer}
  ]

  # Single source of truth: derive the cast types from the specs above.
  @types Map.new(@specs, fn {field, _env, _key, type} ->
           {field, type}
         end)

  # Returns `{values, sources}` for the editable flaresolverr.* keys.
  #
  # Values come only from the merged runtime config, which is the same thing
  # `Mydia.Indexers.FlareSolverr.get_config/0` reads. `all_db` is consulted to
  # label a field ENV / DB / Default and for nothing else.
  #
  # A second reader here is precisely how the row's Enabled badge came to
  # contradict the client's "FlareSolverr is disabled": the badge read the
  # ConfigSetting rows while the client read the cached merged config, and the
  # two disagreed for as long as the database layer was being dropped at boot.
  # Reading rows for values again would reintroduce that class of bug even
  # though the underlying boot defect is fixed.
  def values_and_sources do
    config = Settings.get_runtime_config()
    fs = config.flaresolverr || %Mydia.Config.Schema.FlareSolverr{}
    all_db = Settings.list_config_settings() |> Map.new(&{&1.key, &1})

    Enum.reduce(@specs, {%{}, %{}}, fn {field, env_var, key, _type}, {values, sources} ->
      source = Settings.config_source(env_var, key, all_db)

      {Map.put(values, field, Map.get(fs, field)), Map.put(sources, key, source)}
    end)
  end

  def changeset(params, sources \\ %{}) do
    changeset =
      {%{built_in: false, built_in_port: 8191}, @types}
      |> Ecto.Changeset.cast(params, Map.keys(@types))
      |> Ecto.Changeset.validate_required([:built_in_port])
      |> Ecto.Changeset.validate_number(:built_in_port, greater_than: 0, less_than: 65_536)
      |> Ecto.Changeset.validate_number(:timeout, greater_than: 0)
      |> Ecto.Changeset.validate_number(:max_timeout, greater_than: 0)
      |> validate_max_timeout_not_below_timeout()

    # Require a URL only when the user is enabling FlareSolverr AND the URL is not
    # already supplied by the environment. An env-sourced URL renders disabled, so
    # it is omitted from the submitted params; requiring it would wrongly block a
    # save whose URL comes from FLARESOLVERR_URL.
    enabling? = Ecto.Changeset.get_field(changeset, :enabled) == true
    url_from_env? = Map.get(sources, "flaresolverr.url") == :env

    built_in? =
      if Map.get(sources, "flaresolverr.built_in") == :env,
        do: Settings.get_runtime_config().flaresolverr.built_in,
        else: Ecto.Changeset.get_field(changeset, :built_in)

    if enabling? and not url_from_env? and not built_in? do
      Ecto.Changeset.validate_required(changeset, [:url])
    else
      changeset
    end
  end

  defp validate_max_timeout_not_below_timeout(changeset) do
    timeout = Ecto.Changeset.get_field(changeset, :timeout)
    max_timeout = Ecto.Changeset.get_field(changeset, :max_timeout)

    if is_integer(timeout) and is_integer(max_timeout) and max_timeout < timeout do
      Ecto.Changeset.add_error(
        changeset,
        :max_timeout,
        "must be greater than or equal to timeout"
      )
    else
      changeset
    end
  end

  # Persist each editable field; env-sourced keys are read-only (env wins at
  # runtime) so they are skipped. Returns `:ok` only when every write succeeds, so
  # the caller never reports success on a failed or partial save.
  def persist(data, sources, user_id) do
    @specs
    |> Enum.filter(fn {_field, _env_var, key, _type} -> Map.get(sources, key) != :env end)
    |> Enum.reduce_while(:ok, fn {field, _env_var, key, _type}, _acc ->
      case Settings.upsert_config_setting(%{
             key: key,
             value: to_string(Map.get(data, field)),
             category: :flaresolverr,
             updated_by_id: user_id
           }) do
        {:ok, _setting} -> {:cont, :ok}
        {:error, changeset} -> {:halt, {:error, changeset}}
      end
    end)
  end

  def form_url(changeset) do
    {saved, sources} = values_and_sources()
    form = Ecto.Changeset.apply_changes(changeset)

    values =
      Enum.reduce(@specs, form, fn {field, _env, key, _type}, values ->
        if Map.get(sources, key) == :env,
          do: Map.put(values, field, Map.get(saved, field)),
          else: values
      end)

    values |> Mydia.Config.Schema.FlareSolverr.effective_url()
  end
end
