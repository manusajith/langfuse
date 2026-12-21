defmodule Langfuse.Test.Profile do
  @moduledoc false
  @derive Jason.Encoder
  defstruct [:password, :created_at]
end
