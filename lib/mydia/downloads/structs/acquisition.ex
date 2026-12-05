defmodule Mydia.Downloads.Structs.Acquisition do
  @moduledoc "The native job, if any, assigned to a Mydia download's workspace owner."

  @enforce_keys [:id, :state, :workspace_path]
  defstruct [:id, :state, :workspace_path]

  def from_response(%{"id" => nil, "state" => nil, "workspace_path" => nil}),
    do: {:ok, nil}

  def from_response(%{"id" => id, "state" => state, "workspace_path" => workspace})
      when is_binary(id) and is_binary(state) and state != "" and is_binary(workspace) do
    case Integer.parse(id) do
      {number, ""} when number > 0 ->
        {:ok, %__MODULE__{id: id, state: state, workspace_path: workspace}}

      _ ->
        {:error, :invalid_acquisition}
    end
  end

  def from_response(_), do: {:error, :invalid_acquisition}
end
