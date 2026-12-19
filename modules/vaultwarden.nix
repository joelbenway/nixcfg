# Copyright (c) Joel Benway
# SPDX-License-Identifier: MIT
{
  config,
  lib,
  pkgs,
  ...
}: let
  ports = import (lib.custom.relativeToRoot "data/ports.nix");
  servicesCatalog = import (lib.custom.relativeToRoot "data/services.nix");
  cfg = config.vaultwarden;
  oidcDeps = lib.custom.oidcServiceDeps config cfg.oidc.enable;
  vaultwardenPkg = config.services.vaultwarden.package.override {
    inherit (config.services.vaultwarden) dbBackend;
  };
  vaultwardenStartScript = pkgs.writeShellScript "vaultwarden-start" ''
    sso_only="''${SSO_ONLY:-false}"
    if [ -z "''${SSO_CLIENT_SECRET:-}" ] && [ "''${sso_only,,}" != "true" ]; then
      config_file="''${CONFIG_FILE:-''${DATA_FOLDER:-data}/config.json}"
      if ! [ -r "$config_file" ] || ! ${lib.getExe pkgs.jq} -e '.sso_client_secret | type == "string" and length > 0' "$config_file" >/dev/null 2>&1; then
        echo "vaultwarden: SSO_CLIENT_SECRET is unavailable; disabling SSO for this startup so native login and sync remain available" >&2
        export SSO_ENABLED=false
      fi
    fi
    exec ${lib.getExe vaultwardenPkg} "$@"
  '';
in {
  options.vaultwarden = {
    enable = lib.mkEnableOption "Vaultwarden password manager";

    domain = lib.mkOption {
      type = lib.types.str;
      default = servicesCatalog.vaultwarden.domain;
      description = "Domain name under which Vaultwarden is reachable";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = ports.vaultwarden.internal;
      description = "Internal HTTP port for Vaultwarden Rocket web server";
    };

    tailscalePort = lib.mkOption {
      type = lib.types.port;
      default = ports.vaultwarden.tailscale;
      description = "Tailscale port for Vaultwarden reverse proxy";
    };

    environmentFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "Path to environment file containing secrets like ADMIN_TOKEN";
    };

    backupDir = lib.mkOption {
      type = lib.types.str;
      default = "/storage/backups/vaultwarden";
      description = "Directory for automated persistent SQLite database backups";
    };

    oidc = {
      enable = lib.mkEnableOption "OpenID Connect SSO authentication for Vaultwarden";

      only = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Require SSO login for all users (SSO_ONLY); keep false so native Bitwarden clients continue working";
      };

      authority = lib.mkOption {
        type = lib.types.str;
        default = "https://${servicesCatalog.authelia.domain}";
        description = "OIDC provider base authority URL (SSO_AUTHORITY)";
      };

      clientId = lib.mkOption {
        type = lib.types.str;
        default = "vaultwarden";
        description = "OIDC client ID registered in Authelia (SSO_CLIENT_ID)";
      };

      clientSecretEnvFile = lib.mkOption {
        type = with lib.types; nullOr (either path str);
        default = null;
        description = "Path to systemd EnvironmentFile containing SSO_CLIENT_SECRET";
      };

      scopes = lib.mkOption {
        type = lib.types.str;
        default = "profile email offline_access";
        description = "Space-separated OIDC scopes requested by Vaultwarden (SSO_SCOPES)";
      };

      pkce = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Enable PKCE S256 for OIDC authorization code flow (SSO_PKCE)";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = !cfg.oidc.enable || (cfg.oidc.clientSecretEnvFile != null);
        message = "vaultwarden.oidc.clientSecretEnvFile must be set when vaultwarden.oidc.enable is true.";
      }
    ];

    firefox.publishedBookmarks.Services = [
      {
        name = "vaultwarden";
        tags = ["vaultwarden" "services"];
        url = "https://${cfg.domain}";
      }
    ];

    services.vaultwarden = {
      enable = true;
      dbBackend = "sqlite";
      backupDir = cfg.backupDir;
      environmentFile =
        lib.optional (cfg.environmentFile != null) cfg.environmentFile;
      config =
        {
          DOMAIN = "https://${cfg.domain}";
          SIGNUPS_ALLOWED = false;
          ROCKET_ADDRESS = "127.0.0.1";
          ROCKET_PORT = cfg.port;
          ROCKET_LOG = "critical";
          WEBSOCKET_ENABLED = true;
        }
        // lib.optionalAttrs cfg.oidc.enable {
          SSO_ENABLED = true;
          SSO_ONLY = cfg.oidc.only;
          SSO_AUTHORITY = cfg.oidc.authority;
          SSO_CLIENT_ID = cfg.oidc.clientId;
          SSO_SCOPES = cfg.oidc.scopes;
          SSO_PKCE = cfg.oidc.pkce;
        };
    };

    systemd.services.vaultwarden = {
      after = oidcDeps;
      wants = oidcDeps;
      # Missing OIDC secret file must not block native login/sync.
      # Vaultwarden 1.37.5 exits with code 12 if SSO_ENABLED=true without SSO_CLIENT_SECRET,
      # so wrap ExecStart to disable SSO at runtime when the secret is unavailable and password login is permitted.
      serviceConfig = {
        EnvironmentFile = lib.mkIf cfg.oidc.enable [
          "-${cfg.oidc.clientSecretEnvFile}"
        ];
        ExecStart = lib.mkIf (cfg.oidc.enable && !cfg.oidc.only) (lib.mkForce "${vaultwardenStartScript}");
      };
    };

    # Impermanence: persist Vaultwarden data and order service after bind mount
    impermanence.persistentServices.vaultwarden = {
      directory = "/var/lib/vaultwarden";
    };

    # Ensure backup directory permissions exist
    systemd.tmpfiles.rules = [
      "d ${cfg.backupDir} 0750 vaultwarden vaultwarden -"
    ];
  };
}
