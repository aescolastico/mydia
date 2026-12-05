defmodule Mydia.Downloads.ImportFile do
  @moduledoc "A durable checkpoint for one source file owned by a download."
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "download_import_files" do
    belongs_to :download, Mydia.Downloads.Download
    belongs_to :media_file, Mydia.Library.MediaFile
    field :source_path, :string
    field :source_size, :integer
    field :source_mtime, :integer
    field :destination_path, :string
    field :state, :string, default: "pending"
    field :error, :string
    timestamps(type: :utc_datetime_usec)
  end

  def changeset(file, attrs) do
    file
    |> cast(attrs, [
      :download_id,
      :media_file_id,
      :source_path,
      :source_size,
      :source_mtime,
      :destination_path,
      :state,
      :error
    ])
    |> validate_required([:download_id, :source_path, :source_size, :state])
    |> validate_inclusion(:state, ~w(pending placing placed imported skipped blocked failed))
    |> unique_constraint([:download_id, :source_path])
    |> foreign_key_constraint(:download_id)
    |> foreign_key_constraint(:media_file_id)
  end
end
