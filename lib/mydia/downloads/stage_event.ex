defmodule Mydia.Downloads.StageEvent do
  @moduledoc "A download's durable stage transitions, excluding frequent progress updates."
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "download_stage_events" do
    belongs_to :download, Mydia.Downloads.Download
    field :stage, :string
    field :state, :string
    field :detail, :string
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
