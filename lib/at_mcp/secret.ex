defmodule AtMcp.Secret do
  @moduledoc """
  A secret value (a password) on its way to the one request that needs it,
  so a crash report, a `FunctionClauseError` or an `inspect` of the
  arguments it rides in never prints it: it inspects as
  `#AtMcp.Secret<redacted>`. Only `reveal/1` gives the value back, where it
  goes into that request.
  """
  @enforce_keys [:value]
  defstruct [:value]

  @doc "Wraps `value`."
  def new(value) when is_binary(value), do: %__MODULE__{value: value}

  @doc "The value, from a secret or (for callers that pass one as it is) a plain string; nil otherwise."
  def reveal(%__MODULE__{value: value}), do: value
  def reveal(value) when is_binary(value), do: value
  def reveal(_), do: nil

  defimpl Inspect do
    def inspect(_secret, _opts), do: "#AtMcp.Secret<redacted>"
  end
end
