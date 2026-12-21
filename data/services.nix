# Copyright (c) Joel Benway
# SPDX-License-Identifier: MIT
let
  ports = import ./ports.nix;
  network = import ./network.nix;
in {
  copyparty = {
    domain = "files.${network.domain}";
    internalPort = ports.copyparty.internal;
    tailscalePort = ports.copyparty.tailscale;
    defaultTailscaleRedirect = true;
    tailscaleMode = "redirect";
    forwardAuth.enable = true;
  };
  actual = {
    domain = "budget.${network.domain}";
    internalPort = ports.actual.internal;
    tailscalePort = ports.actual.tailscale;
    tailscaleMode = "redirect";
    extraCaddyConfig = ''
      header Cross-Origin-Resource-Policy cross-origin
    '';
  };
  jellyfin = {
    domain = "jellyfin.${network.domain}";
    internalPort = ports.jellyfin.internal;
    tailscalePort = ports.jellyfin.tailscale;
    tailscaleMode = "redirect";
  };
  forgejo = {
    domain = "git.${network.domain}";
    internalPort = ports.forgejo.internal;
    tailscalePort = ports.forgejo.tailscale;
    tailscaleMode = "redirect";
  };
  vaultwarden = {
    domain = "vault.${network.domain}";
    internalPort = ports.vaultwarden.internal;
    tailscalePort = ports.vaultwarden.tailscale;
    tailscaleMode = "redirect";
    forwardAuth = {
      enable = true;
      paths = ["/admin*"];
    };
  };
  beszel = {
    domain = "metrics.${network.domain}";
    internalPort = ports.beszel.internal;
    tailscalePort = ports.beszel.tailscale;
    tailscaleMode = "redirect";
  };
  ntfy = {
    domain = "notify.${network.domain}";
    internalPort = ports.ntfy.internal;
    tailscalePort = ports.ntfy.tailscale;
  };
  authelia = {
    domain = "auth.${network.domain}";
    internalPort = ports.authelia.internal;
    tailscalePort = ports.authelia.tailscale;
    tailscaleMode = "redirect";
  };
}
