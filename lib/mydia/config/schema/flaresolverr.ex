defmodule Mydia.Config.Schema.FlareSolverr do
  @moduledoc """
  The `flaresolverr` section of `Mydia.Config.Schema`.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  embedded_schema do
    field :enabled, :boolean, default: false
    field :built_in, :boolean, default: false
    field :built_in_port, :integer, default: 8191
    field :url, :string
    field :timeout, :integer, default: 60_000
    field :max_timeout, :integer, default: 120_000
    # Why the default is 1: see "Concurrency" in Mydia.Indexers.FlareSolverr.
    field :max_concurrent_requests, :integer, default: 1
  end

  @type t :: %__MODULE__{}

  def changeset(schema, attrs) do
    schema
    |> cast(attrs, [
      :enabled,
      :built_in,
      :built_in_port,
      :url,
      :timeout,
      :max_timeout,
      :max_concurrent_requests
    ])
    |> validate_url()
    |> validate_required([:built_in_port])
    |> validate_number(:built_in_port, greater_than: 0, less_than: 65_536)
    |> validate_number(:timeout, greater_than: 0)
    |> validate_number(:max_timeout, greater_than: 0)
    |> validate_number(:max_concurrent_requests, greater_than: 0)
  end

  @doc "The managed loopback endpoint or the saved external service URL."
  def effective_url(%{built_in: true, built_in_port: port}), do: "http://127.0.0.1:#{port}"
  def effective_url(config), do: Map.get(config, :url)

  defp validate_url(changeset) do
    enabled = get_field(changeset, :enabled)
    url = get_field(changeset, :url)

    if enabled && !get_field(changeset, :built_in) && (is_nil(url) || url == "") do
      add_error(changeset, :url, "is required when FlareSolverr is enabled")
    else
      changeset
    end
  end
end
