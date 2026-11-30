defmodule Mydia.Config.Schema.BuiltInUsenet do
  @moduledoc "Settings for Mydia's explicitly enabled native NZB client."
  use Ecto.Schema
  import Ecto.Changeset
  @derive {Inspect, except: [:providers]}
  @primary_key false
  embedded_schema do
    field :enabled, :boolean, default: false
    field :download_path, :string, default: "/data/usenet"
    field :state_path, :string, default: "/config/usenet"
    field :api_port, :integer, default: 3031
    field :priority, :integer, default: 10
    field :concurrent_downloads, :integer, default: 3
    field :download_limit_kib, :integer
    field :min_free_space_gb, :integer, default: 5
    field :direct_unpack, :boolean, default: false
    embeds_many :providers, Mydia.Config.Schema.UsenetProvider, on_replace: :delete
  end

  @fields ~w(enabled download_path state_path api_port priority concurrent_downloads download_limit_kib min_free_space_gb direct_unpack)a
  def fields, do: @fields

  def env_vars,
    do: Enum.map(@fields ++ [:providers], &{&1, "MYDIA_USENET_" <> String.upcase(to_string(&1))})

  def changeset(config, attrs) do
    config
    |> cast(attrs, @fields)
    |> cast_embed(:providers)
    |> validate_required([
      :download_path,
      :state_path,
      :api_port,
      :concurrent_downloads,
      :priority,
      :min_free_space_gb
    ])
    |> validate_number(:api_port, greater_than: 0, less_than_or_equal_to: 65535)
    |> validate_number(:priority, greater_than_or_equal_to: 0)
    |> validate_number(:concurrent_downloads, greater_than: 0, less_than_or_equal_to: 20)
    |> validate_number(:download_limit_kib, greater_than: 0)
    |> validate_number(:min_free_space_gb, greater_than_or_equal_to: 0)
    |> validate_paths()
    |> validate_providers()
  end

  defp validate_paths(changeset) do
    Enum.reduce([:download_path, :state_path], changeset, fn field, cs ->
      validate_change(cs, field, &validate_path/2)
    end)
  end

  defp validate_path(field, path) do
    if Path.type(path) == :absolute and path != "/" and Path.expand(path) == path,
      do: [],
      else: [{field, "must be an absolute normalized directory"}]
  end

  defp validate_providers(cs) do
    providers = get_field(cs, :providers)
    ids = Enum.map(providers, & &1.id)

    cond do
      get_field(cs, :enabled) and providers == [] ->
        add_error(cs, :providers, "add and test a provider before enabling")

      length(ids) != length(Enum.uniq(ids)) ->
        add_error(cs, :providers, "provider IDs must be unique")

      true ->
        cs
    end
  end
end
