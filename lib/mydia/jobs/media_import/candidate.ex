defmodule Mydia.Jobs.MediaImport.Candidate do
  @moduledoc false

  @enforce_keys [:path, :name, :size, :import_name]
  defstruct [:path, :name, :size, :import_name, :parsed, identity: :filename, unresolved?: false]
end
