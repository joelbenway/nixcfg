# Copyright (c) Joel Benway
# SPDX-License-Identifier: MIT
{lib, ...}: let
  keys = import (lib.custom.relativeToRoot "data/keys.nix");
in
  import (lib.custom.relativeToRoot "users/common") {
    inherit lib;
    username = "katy";
    description = "Katy Benway";
    uid = 1001;
    authorizedKeys = [keys.joel keys.katy];
  }
