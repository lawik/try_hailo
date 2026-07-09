defmodule TryHailo.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children =
      [
        # Children for all targets
        # Starts a worker by calling: TryHailo.Worker.start_link(arg)
        # {TryHailo.Worker, arg},
      ] ++ target_children()

    # See https://elixir.hexdocs.pm/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: TryHailo.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # List all child processes to be supervised
  if Mix.target() == :host do
    defp target_children() do
      [
        # Children that only run on the host during development or test.
        # In general, prefer using `config/host.exs` for differences.
        #
        # Starts a worker by calling: Host.Worker.start_link(arg)
        # {Host.Worker, arg},
      ]
    end
  else
    defp target_children() do
      # TryHailo.LLM and TryHailo.Whisper each hold one model resident on the
      # accelerator (Whisper shares the LLM's vdevice). Only start them where
      # the bodge_hailo NIF is present (rpi5 with the Hailo stack).
      if Code.ensure_loaded?(BodgeHailo), do: [TryHailo.LLM, TryHailo.Whisper], else: []
    end
  end
end
