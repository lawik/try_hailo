# TryHailo

A Raspberry Pi 5 Nerves app for trying the Hailo AI accelerators end to end:
both the Hailo-8/8L and the Hailo-10H are built into one firmware and selected
at runtime, including HailoRT GenAI **LLM** inference on the Hailo-10H.

## Hailo stack

- **HailoRT runtime + PCIe driver + firmware** ship via NBPR as per-chip binary
  packages: `nbpr_hailo8` (HailoRT 4.24.0) and `nbpr_hailo10` (HailoRT 5.3.0).
  Both are installed, so their libs/drivers coexist (`hailo_pci` vs
  `hailo1x_pci`, `libhailort.so.4` vs `.so.5`).
- **`nx_hailo`** (fork at `~/ai/nx/hailo`, branch `feat/genai-llm`) provides the
  Nx/HailoRT NIF. It builds one shared object per chip (`libnx_hailo8.so` /
  `libnx_hailo10.so`) and `NxHailo` dispatches to the active one at runtime.
- **`NxHailo.LLM`** wraps the HailoRT GenAI LLM API (streaming token generation).
- **`NxHailo.Models`** downloads HEF models onto `/data` at runtime — models are
  **not** shipped in the firmware.

Everything Hailo is scoped to `:rpi5` in `mix.exs`.

## Build & run (rpi5)

The rpi5 system targets OTP 29, so build with a matching host toolchain. First
populate the NBPR artifact cache for each chip (the `nx_hailo` NIF links against
these staged SDKs and can't fetch them mid-compile):

```sh
cd ../nbpr
mise x -- bash -c 'MIX_TARGET=rpi5 mix nbpr.build NBPR.Hailo8'
mise x -- bash -c 'MIX_TARGET=rpi5 mix nbpr.build NBPR.Hailo10'
```

Then build and burn the firmware:

```sh
export MIX_TARGET=rpi5
mise x -- bash -c 'mix deps.get && mix firmware'   # `firmware` runs nbpr.fetch first
mix burn
```

## On the device

```elixir
TryHailo.Hailo.available_backends()   #=> [:hailo8, :hailo10]
TryHailo.Hailo.use_hailo10()
TryHailo.Hailo.version()              # libhailort loaded + reachable
TryHailo.Hailo.driver_loaded?()       # hailo1x_pci present
TryHailo.Hailo.pci()                  # accelerator on PCIe

# LLM (Hailo-10H): download a HEF, then generate
{:ok, path} = NxHailo.Models.download("https://.../some-llm.hef")
TryHailo.Hailo.chat(path, "Say hello in one sentence.")
```

### Can it choose the right tool?

`TryHailo.Decisions` scores an LLM on fixed cases (device events, device reports,
what to do next in a task) through epix, with simulated tools:

```elixir
{:ok, hef} = BodgeHailo.Models.download(BodgeHailo.Models.genai_url("Qwen3-1.7B-Instruct"))
TryHailo.Decisions.run(hef)
```

`TryHailo.Decisions.run_lua(hef)` does the same for epix's `lua_eval`, and
`TryHailo.Reports.run(hef)` asks whether the model can spot what is worth a look in
a device's status report. Pass `:decide` to `TryHailo.Decisions.run/2` to score
another model on the same cases. All of it needs epix and bodge_hailo from
16 December 2026 or later.

## Targets

Nerves applications produce images for hardware targets based on the
`MIX_TARGET` environment variable. If `MIX_TARGET` is unset, `mix` builds an
image that runs on the host (e.g., your laptop). This is useful for executing
logic tests, running utilities, and debugging. Other targets are represented by
a short name like `rpi3` that maps to a Nerves system image for that platform.
All of this logic is in the generated `mix.exs` and may be customized. For more
information about targets see:

https://nerves.hexdocs.pm/supported-targets.html

## Getting Started

To start your Nerves app:
  * `export MIX_TARGET=my_target` or prefix every command with
    `MIX_TARGET=my_target`. For example, `MIX_TARGET=rpi3`
  * Install dependencies with `mix deps.get`
  * Create firmware with `mix firmware`
  * Burn to an SD card with `mix burn`

## Learn more

  * Official docs: https://nerves.hexdocs.pm/getting-started.html
  * Official website: https://nerves-project.org/
  * Forum: https://elixirforum.com/c/nerves-forum
  * Elixir Slack #nerves channel: https://elixir-slack.community/
  * Elixir Discord #nerves channel: https://discord.gg/elixir
  * Source: https://github.com/nerves-project/nerves
