# Copyright (c) Joel Benway
# SPDX-License-Identifier: MIT
{lib, ...}: {
  imports = [
    ../common/workstation.nix
    (lib.custom.relativeToRoot "hardware/coffeelake.nix")
  ];

  # Stationary desktop wired on skylab; routes to 192.168.69.50 directly via michael
  tailscale.acceptRoutes = false;

  disko.devices = (import ./disks.nix {inherit lib;}).disko.devices;
}
