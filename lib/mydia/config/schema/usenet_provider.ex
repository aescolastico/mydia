defmodule Mydia.Config.Schema.UsenetProvider do
  @moduledoc "A verified-TLS Usenet provider. Lower priority numbers are tried first."
  use Ecto.Schema
  import Ecto.Changeset
  @primary_key false
  @derive {Jason.Encoder,
           only: [:id, :host, :port, :username, :password, :connections, :priority]}
  embedded_schema do
    field :id, :string
    field :host, :string
    field :port, :integer, default: 563
    field :username, :string
    field :password, :string, redact: true
    field :connections, :integer, default: 10
    field :priority, :integer, default: 0
  end

  def changeset(provider, attrs) do
    provider
    |> cast(attrs, [:id, :host, :port, :username, :password, :connections, :priority])
    |> validate_required([:id, :host, :port, :connections, :priority])
    |> validate_format(:host, ~r/\A[a-zA-Z0-9.:-]+\z/)
    |> validate_number(:port, greater_than: 0, less_than_or_equal_to: 65535)
    |> validate_number(:connections, greater_than: 0, less_than_or_equal_to: 100)
    |> validate_number(:priority, greater_than_or_equal_to: 0, less_than_or_equal_to: 65535)
    |> validate_credentials()
  end

  defp validate_credentials(changeset) do
    if is_nil(get_field(changeset, :username)) == is_nil(get_field(changeset, :password)),
      do: changeset,
      else: add_error(changeset, :username, "username and password are required together")
  end
end
