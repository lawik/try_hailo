defmodule TryHailo.MixProject do
  use Mix.Project

  @app :try_hailo
  @version "0.1.0"
  @all_targets [:bbb, :mangopi_mq_pro, :qemu_aarch64, :rpi, :rpi0, :rpi0_2, :rpi2, :rpi3, :rpi4, :rpi5, :x86_64]

  def project do
    [
      app: @app,
      version: @version,
      elixir: "~> 1.20",
      archives: [nerves_bootstrap: "~> 1.15"],
      listeners: listeners(Mix.target(), Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      releases: [{@app, release()}]
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger, :runtime_tools],
      mod: {TryHailo.Application, []}
    ]
  end

  def cli do
    [preferred_targets: [run: :host, test: :host]]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      # Dependencies for all targets
      {:nerves, "~> 1.13", runtime: false},
      {:shoehorn, "~> 0.9.1"},
      {:ring_logger, "~> 0.11.0"},
      {:toolshed, "~> 0.4.0"},

      # Allow Nerves.Runtime on host to support development, testing and CI.
      # See config/host.exs for usage.
      {:nerves_runtime, "~> 0.13.12"},

      # Dependencies for all targets except :host
      {:nerves_pack, "~> 0.7.1", targets: @all_targets},

      # Dependencies for specific targets
      # NOTE: It's generally low risk and recommended to follow minor version
      # bumps to Nerves systems. Since these include Linux kernel and Erlang
      # version updates, please review their release notes in case
      # changes to your application are needed.
      {:nerves_system_bbb, "~> 2.19", runtime: false, targets: :bbb},
      {:nerves_system_mangopi_mq_pro, "~> 0.6", runtime: false, targets: :mangopi_mq_pro},
      {:nerves_system_qemu_aarch64, "~> 0.1", runtime: false, targets: :qemu_aarch64},
      {:nerves_system_rpi, "~> 2.0", runtime: false, targets: :rpi},
      {:nerves_system_rpi0, "~> 2.0", runtime: false, targets: :rpi0},
      {:nerves_system_rpi0_2, "~> 2.0", runtime: false, targets: :rpi0_2},
      {:nerves_system_rpi2, "~> 2.0", runtime: false, targets: :rpi2},
      {:nerves_system_rpi3, "~> 2.0", runtime: false, targets: :rpi3},
      {:nerves_system_rpi4, "~> 2.0", runtime: false, targets: :rpi4},
      {:nerves_system_rpi5, "~> 2.1", runtime: false, targets: :rpi5},
      {:nerves_system_x86_64, "~> 1.24", runtime: false, targets: :x86_64},

      # --- Hailo AI accelerator stack (rpi5 only) --------------------------
      # NBPR ships HailoRT (runtime + PCIe driver + firmware) into the rootfs
      # as per-chip binary packages. Both chips are installed so the backend is
      # a runtime choice (see config/target.exs, BodgeHailo.put_backend/1).
      # Path deps against the local workspace; once published these become
      #   {:nbpr, "~> 0.2"}
      #   {:nbpr_hailo8,  "~> 4.24", organization: "nbpr"}
      #   {:nbpr_hailo10, "~> 5.3",  organization: "nbpr"}
      {:nbpr, path: "../nbpr/nbpr", targets: :rpi5},
      {:nbpr_hailo8, path: "../nbpr/packages/nbpr_hailo8", targets: :rpi5},
      {:nbpr_hailo10, path: "../nbpr/packages/nbpr_hailo10", targets: :rpi5},

      # The Nx/HailoRT NIF fork with runtime hailo8/hailo10 selection + GenAI
      # LLM support. Compiled against the HailoRT SDKs that the nbpr packages
      # stage (see config/target.exs).
      {:bodge_hailo, path: Path.expand("~/sprawl/bodge_hailo"), targets: :rpi5},

      # Epix LLM/agent harness. Its model calls go through a pluggable
      # `Epix.Backend`; `TryHailo.Epix.Backend` runs them on the local Hailo-10H
      # LLM instead of a remote req_llm provider. Available on all targets (pure
      # Elixir) so the backend module compiles on host too.
      {:epix, path: Path.expand("~/ai/epix")}
    ]
  end

  # `mix nbpr.fetch` pulls (or source-builds) each nbpr_* package's binaries
  # into its priv before firmware is assembled — and before bodge_hailo's NIF
  # compiles against the staged HailoRT SDKs. Only needed on the rpi5 target.
  defp aliases do
    if Mix.target() == :rpi5 do
      [firmware: ["nbpr.fetch", "firmware"]]
    else
      []
    end
  end

  def release do
    [
      overwrite: true,
      # Erlang distribution is not started automatically.
      # See https://nerves-pack.hexdocs.pm/readme.html#erlang-distribution
      cookie: "#{@app}_cookie",
      include_erts: &Nerves.Release.erts/0,
      steps: [&Nerves.Release.init/1, :assemble],
      strip_beams: Mix.env() == :prod or [keep: ["Docs"]]
    ]
  end

  # Uncomment the following line if using Phoenix > 1.8.
  # defp listeners(:host, :dev), do: [Phoenix.CodeReloader]
  defp listeners(_, _), do: []
end
