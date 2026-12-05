defmodule Mydia.Downloads.Structs.FileHint do
  @moduledoc "An original source filename associated with an unchanged downloaded path."

  @enforce_keys [:path, :name_hint]
  defstruct [:path, :name_hint]
end
