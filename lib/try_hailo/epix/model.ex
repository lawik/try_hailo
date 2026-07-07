defmodule TryHailo.Epix.Model do
  @moduledoc """
  The backend-interpreted model handle for `TryHailo.Epix.Backend`.

  Epix's `config.model` is whatever the chosen backend understands. The Hailo
  backend takes one of these (or a bare HEF path string, normalized by `new/1`):

    * `:hef`     - path to the HEF on the device (required)
    * `:id`      - display id (defaults to the HEF basename)
    * `:think`   - let the model reason first (default `false`, thinking off)
    * `:timeout` - per-token read timeout in ms (default 30000)
  """

  @enforce_keys [:hef]
  defstruct [:hef, :id, think: false, timeout: 30_000]

  @type t :: %__MODULE__{
          hef: String.t(),
          id: String.t() | nil,
          think: boolean(),
          timeout: pos_integer()
        }

  @doc "Normalizes `config.model` (a struct or a bare HEF path) into a `Model`."
  @spec new(t() | String.t()) :: t()
  def new(%__MODULE__{id: nil} = model), do: %{model | id: Path.basename(model.hef)}
  def new(%__MODULE__{} = model), do: model
  def new(hef) when is_binary(hef), do: %__MODULE__{hef: hef, id: Path.basename(hef)}
end
