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
  cfg = config.actual;
  preStartSql =
    lib.optionalString (!cfg.oidc.enable) ''
      INSERT INTO auth (method, display_name, active)
      VALUES ('password', 'Password', 1)
      ON CONFLICT (method) DO UPDATE SET active = 1;

    ''
    + ''
      UPDATE auth SET active = 0
      WHERE method = 'header';
    '';
in {
  options.actual = {
    enable = lib.mkEnableOption "Actual Budget";

    port = lib.mkOption {
      type = lib.types.port;
      default = ports.actual.internal;
      description = "Port for Actual Budget web interface";
    };

    hostname = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1";
      description = "Address for Actual Budget to listen on";
    };

    dataDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/actual";
      description = "Directory for Actual Budget data";
    };

    oidc = {
      enable = lib.mkEnableOption "OpenID Connect authentication for Actual Budget";

      discoveryUrl = lib.mkOption {
        type = lib.types.str;
        default = "https://${servicesCatalog.authelia.domain}";
        description = "OIDC provider base URL or discovery endpoint URL";
      };

      clientId = lib.mkOption {
        type = lib.types.str;
        default = "actual";
        description = "OIDC client ID registered in Authelia";
      };

      clientSecretEnvFile = lib.mkOption {
        type = with lib.types; nullOr (either path str);
        default = null;
        description = "Path to systemd EnvironmentFile containing ACTUAL_OPENID_CLIENT_SECRET";
      };

      authMethod = lib.mkOption {
        type = lib.types.enum ["openid" "oauth2"];
        default = "oauth2";
        description = "Actual Server OpenID client authentication method";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = !cfg.oidc.enable || (cfg.oidc.clientSecretEnvFile != null);
        message = "actual.oidc.clientSecretEnvFile must be set when actual.oidc.enable is true.";
      }
    ];

    firefox.publishedBookmarks.Services = [
      {
        name = "actual";
        tags = ["actual" "services"];
        url = "https://${servicesCatalog.actual.domain}";
      }
    ];

    services.actual = {
      enable = true;
      openFirewall = false;
      settings =
        {
          port = cfg.port;
          hostname = cfg.hostname;
          dataDir = cfg.dataDir;
          loginMethod =
            if cfg.oidc.enable
            then "openid"
            else "password";
          allowedLoginMethods =
            if cfg.oidc.enable
            then ["openid" "password"]
            else ["password"];
          trustedProxies = ["127.0.0.1" "::1"];
        }
        // lib.optionalAttrs cfg.oidc.enable {
          openId = {
            discoveryURL = cfg.oidc.discoveryUrl;
            client_id = cfg.oidc.clientId;
            server_hostname = "https://${servicesCatalog.actual.domain}";
            authMethod = cfg.oidc.authMethod;
          };
        };
    };

    systemd.services.actual = {
      after = lib.mkIf cfg.oidc.enable (
        ["caddy.service"]
        ++ lib.optional (config.authelia.enable or false) "authelia-main.service"
      );
      wants = lib.mkIf cfg.oidc.enable (
        ["caddy.service"]
        ++ lib.optional (config.authelia.enable or false) "authelia-main.service"
      );
      serviceConfig.EnvironmentFile = lib.mkIf cfg.oidc.enable [cfg.oidc.clientSecretEnvFile];
      preStart = lib.mkAfter ''
        DB_FILE="${cfg.dataDir}/server-files/account.sqlite"
        if [[ -f "$DB_FILE" ]]; then
          HAS_AUTH=$(${pkgs.sqlite}/bin/sqlite3 "$DB_FILE" "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='auth';" 2>/dev/null || echo 0)
          if [[ "$HAS_AUTH" -eq 1 ]]; then
            ${pkgs.sqlite}/bin/sqlite3 "$DB_FILE" ${lib.escapeShellArg preStartSql}
          fi
        fi
      '';
    };
  };
}
