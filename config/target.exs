import Config

# Use Ringlogger as the logger backend and remove :console.
# See https://ring-logger.hexdocs.pm/readme.html for more information on
# configuring ring_logger.

config :logger, backends: [RingLogger]

# Use shoehorn to start the main application. See the shoehorn
# library documentation for more control in ordering how OTP
# applications are started and handling failures.

config :shoehorn, init: [:nerves_runtime, :nerves_pack]

# --- bodge_hailo / HailoRT (Hailo-8 + Hailo-10H) -------------------------------
# bodge_hailo cross-compiles one NIF per chip against that chip's staged HailoRT
# SDK, so both are selectable at runtime. The SDKs come from NBPR's stable
# global artifact cache (populated by `mix nbpr.build`/`nbpr.fetch`), NOT the
# packages' _build priv — nbpr.fetch can't stage priv before this NIF compiles.
if Mix.target() == :rpi5 do
  find_cache = fn app ->
    [System.user_home!(), ".local/share/nerves/nbpr", "#{app}-*-nerves_system_rpi5-*"]
    |> Path.join()
    |> Path.wildcard()
    |> Enum.filter(&File.dir?/1)
    |> List.last()
  end

  hailo8_cache = find_cache.("nbpr_hailo8")
  hailo10_cache = find_cache.("nbpr_hailo10")

  if is_nil(hailo8_cache) and is_nil(hailo10_cache) do
    Mix.raise("""
    No nbpr_hailo8/nbpr_hailo10 artifact found in the NBPR cache. Build at least
    one before building firmware (they can't be fetched mid-compile):

        cd ../nbpr && MIX_TARGET=rpi5 mix nbpr.build NBPR.Hailo8
        cd ../nbpr && MIX_TARGET=rpi5 mix nbpr.build NBPR.Hailo10
    """)
  end

  sdk = fn
    nil, _prefix ->
      []

    cache, prefix ->
      [
        {:"#{prefix}_include_dir", Path.join(cache, "staging/usr/include")},
        {:"#{prefix}_lib_dir", Path.join(cache, "staging/usr/lib")}
      ]
  end

  # No :backend here: BodgeHailo detects the chip that's physically present (via
  # its bound PCIe driver) at runtime. Override with BodgeHailo.put_backend/1
  # before first use if a board ever has both chips.
  # model_dir defaults to /data/bodge_hailo/models (BodgeHailo.Models).
  config :bodge_hailo,
         sdk.(hailo8_cache, :hailo8) ++ sdk.(hailo10_cache, :hailo10)

  # Runtime lib dirs (distinct from the build-time SDK dirs above): each chip's
  # libhailort + its unversioned proto/spdlog helpers now ship in that chip's
  # nbpr package priv, not /usr/lib. BodgeHailo dlopens the right one from here at
  # runtime, so the two HailoRT majors can never collide on the loader path.
  config :bodge_hailo,
    hailo8_runtime_lib_dir: {:priv, :nbpr_hailo8, "usr/lib"},
    hailo10_runtime_lib_dir: {:priv, :nbpr_hailo10, "usr/lib"}
end

# Enable the system startup guard to check that all OTP applications
# started. If they didn't and you're on a Nerves system that supports
# test runs of new firmware, the firmware will automatically roll
# back to the previous version. Delete this if implementing your own
# way of validating that firmware is good.
config :nerves_runtime, startup_guard_enabled: true

# Erlinit can be configured without a rootfs_overlay. See
# https://github.com/nerves-project/erlinit/ for more information on
# configuring erlinit.

# Advance the system clock on devices without a real-time clock.
config :nerves, :erlinit, update_clock: true

# Configure the device for SSH IEx prompt access and firmware updates
#
# * See https://nerves-ssh.hexdocs.pm/readme.html for general SSH configuration
# * See https://ssh-subsystem-fwup.hexdocs.pm/readme.html for firmware updates

keys =
  System.user_home!()
  |> Path.join(".ssh/id_{rsa,ecdsa,ed25519}.pub")
  |> Path.wildcard()

if keys == [],
  do:
    Mix.raise("""
    No SSH public keys found in ~/.ssh. An ssh authorized key is needed to
    log into the Nerves device and update firmware on it using ssh.
    See your project's config.exs for this error message.
    """)

config :nerves_ssh,
  authorized_keys: Enum.map(keys, &File.read!/1)

# Configure the network using vintage_net
#
# Update regulatory_domain to your 2-letter country code E.g., "US"
#
# See https://github.com/nerves-networking/vintage_net for more information
config :vintage_net,
  regulatory_domain: "00",
  config: [
    {"usb0", %{type: VintageNetDirect}},
    {"eth0",
     %{
       type: VintageNetEthernet,
       ipv4: %{method: :dhcp}
     }},
    {"wlan0", %{type: VintageNetWiFi}}
  ]

config :mdns_lite,
  # The `hosts` key specifies what hostnames mdns_lite advertises.  `:hostname`
  # advertises the device's hostname.local. For the official Nerves systems, this
  # is "nerves-<4 digit serial#>.local".  The `"nerves"` host causes mdns_lite
  # to advertise "nerves.local" for convenience. If more than one Nerves device
  # is on the network, it is recommended to delete "nerves" from the list
  # because otherwise any of the devices may respond to nerves.local leading to
  # unpredictable behavior.

  hosts: [:hostname, "nerves"],
  ttl: 120,

  # Advertise the following services over mDNS.
  services: [
    %{
      protocol: "ssh",
      transport: "tcp",
      port: 22
    },
    %{
      protocol: "sftp-ssh",
      transport: "tcp",
      port: 22
    },
    %{
      protocol: "epmd",
      transport: "tcp",
      port: 4369
    }
  ]

# Import target specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
# Uncomment to use target specific configurations

# import_config "#{Mix.target()}.exs"
