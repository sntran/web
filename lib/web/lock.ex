defmodule Web.Lock do
  @moduledoc """
  A lock of the Web Locks API, as `Lock`: the callback of
  `Web.LockManager.request/3` gets it when the lock is granted.

  The fields are the attributes of the Standard: `name`, the name of the
  resource, and `mode`, `"exclusive"` or `"shared"`.

  ## Examples

      iex> Web.await(Web.LockManager.request("lock doc", fn lock -> {lock.name, lock.mode} end))
      {"lock doc", "exclusive"}
  """

  defstruct name: "", mode: "exclusive"

  @typedoc "A held lock."
  @type t :: %__MODULE__{name: String.t(), mode: String.t()}
end
