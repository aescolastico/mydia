defmodule Mydia.Downloads.Structs.RecoveryTarget do
  @moduledoc false
  @enforce_keys [:media_item_id, :type]
  defstruct [:media_item_id, :type, :episode_id, :season_number]
end
