# Copyright (c) Joel Benway
# SPDX-License-Identifier: MIT
{
  config,
  lib,
  pkgs,
  utils,
  ...
}: let
  ports = import (lib.custom.relativeToRoot "data/ports.nix");
  servicesCatalog = import (lib.custom.relativeToRoot "data/services.nix");
  cfg = config.forgejo;
  dataDirMountUnit = "${utils.escapeSystemdPath cfg.dataDir}.mount";
  useDockerRunner = cfg.runner.enable && lib.any (l: lib.hasInfix ":docker" l) cfg.runner.labels;
  oidcAuthArgs = lib.escapeShellArgs (
    lib.optional cfg.oidc.skipLocal2fa "--skip-local-2fa"
    ++ map (s: "--scopes=${s}") cfg.oidc.scopes
  );
in {
  options.forgejo = {
    enable = lib.mkEnableOption "Forgejo self-hosted software forge and Actions runner";

    package = lib.mkPackageOption pkgs "forgejo" {};

    domain = lib.mkOption {
      type = lib.types.str;
      default = servicesCatalog.forgejo.domain;
      description = "Domain name for Forgejo web interface";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = ports.forgejo.internal;
      description = "Internal HTTP port for Forgejo";
    };

    sshPort = lib.mkOption {
      type = lib.types.port;
      default = ports.forgejo.ssh;
      description = "SSH port for Git operations";
    };

    tailscalePort = lib.mkOption {
      type = lib.types.port;
      default = ports.forgejo.tailscale;
      description = "Tailscale port for Forgejo reverse proxy";
    };

    dataDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/forgejo";
      description = "State directory for Forgejo data, repositories, and SQLite database";
    };

    backupDir = lib.mkOption {
      type = lib.types.str;
      default = "/storage/backups/forgejo";
      description = "Directory for automated daily compressed dumps";
    };

    admin = {
      username = lib.mkOption {
        type = lib.types.str;
        default = "joel";
        description = "Administrator username";
      };

      email = lib.mkOption {
        type = lib.types.str;
        default = "joel@benway.me";
        description = "Administrator email address";
      };

      passwordFile = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        description = "Path to file containing administrator password";
      };
    };

    runner = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Enable Forgejo Actions runner daemon";
      };

      labels = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [
          "native:host"
          "docker:docker://docker.io/node:20-bookworm"
        ];
        description = "Runner labels for Forgejo Actions";
      };
    };

    oidc = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Enable OpenID Connect SSO authentication via Authelia";
      };

      providerName = lib.mkOption {
        type = lib.types.str;
        default = "authelia";
        description = "Authentication source name shown on the Forgejo login page";
      };

      clientId = lib.mkOption {
        type = lib.types.str;
        default = "forgejo";
        description = "OIDC client ID registered in Authelia";
      };

      clientSecretFile = lib.mkOption {
        type = with lib.types; nullOr (either path str);
        default = null;
        description = "Path to file containing plaintext OIDC client secret matching Authelia";
      };

      autoDiscoverUrl = lib.mkOption {
        type = lib.types.str;
        default = "https://${servicesCatalog.authelia.domain}/.well-known/openid-configuration";
        description = "OIDC auto-discovery endpoint URL";
      };

      scopes = lib.mkOption {
        type = with lib.types; coercedTo str (s: lib.filter (x: x != "") (lib.splitString " " s)) (listOf str);
        default = ["openid" "email" "profile" "groups"];
        description = "OIDC scopes requested from Authelia";
      };

      autoRegister = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Automatically register new users signing in through OIDC";
      };

      skipLocal2fa = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Skip Forgejo local 2FA prompts for users authenticated via OIDC";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = !cfg.oidc.enable || (cfg.oidc.clientSecretFile != null);
        message = "forgejo.oidc.clientSecretFile must be set when forgejo.oidc.enable is true.";
      }
    ];

    # 1. Forgejo Web & Git Service
    services.forgejo = {
      enable = true;
      inherit (cfg) package;
      stateDir = cfg.dataDir;

      database = {
        type = "sqlite3";
        createDatabase = true;
        path = "${cfg.dataDir}/data/forgejo.db";
      };

      dump = {
        enable = true;
        interval = "04:30";
        type = "tar.zst";
        backupDir = cfg.backupDir;
      };

      settings = {
        DEFAULT = {
          APP_NAME = "Joel's Forge";
        };

        server = {
          DOMAIN = cfg.domain;
          ROOT_URL = "https://${cfg.domain}/";
          HTTP_ADDR = "127.0.0.1";
          HTTP_PORT = cfg.port;

          # Built-in SSH daemon on dedicated port
          START_SSH_SERVER = true;
          SSH_PORT = cfg.sshPort;
          SSH_LISTEN_PORT = cfg.sshPort;
          SSH_DOMAIN = cfg.domain;
        };

        service = {
          DISABLE_REGISTRATION = true;
          REQUIRE_SIGNIN_VIEW = false;
        };

        actions = {
          ENABLED = true;
        };

        security = {
          MIN_PASSWORD_LENGTH = 4;
          PASSWORD_COMPLEXITY = "off";
        };

        session = {
          COOKIE_SECURE = true;
        };

        oauth2_client = lib.mkIf cfg.oidc.enable {
          ENABLE_AUTO_REGISTRATION = cfg.oidc.autoRegister;
          ACCOUNT_LINKING = "auto";
          USERNAME = "preferred_username";
          UPDATE_AVATAR = false;
        };
      };
    };

    # 2. Forgejo systemd service ordering and namespace hardening
    systemd.services.forgejo-secrets = {
      after = lib.optionals (config.impermanence.enable or false) [dataDirMountUnit];
      wants = lib.optionals (config.impermanence.enable or false) [dataDirMountUnit];
      serviceConfig = {
        StateDirectory = "forgejo forgejo/custom forgejo/custom/conf forgejo/data";
        StateDirectoryMode = "0750";
        ReadWritePaths = lib.mkForce [cfg.dataDir];
        ExecStartPre = [
          "+${pkgs.coreutils}/bin/mkdir -p ${cfg.dataDir}/custom/conf ${cfg.dataDir}/data"
          "+${pkgs.coreutils}/bin/chown -R forgejo:forgejo ${cfg.dataDir}"
          "+${pkgs.coreutils}/bin/chmod -R u=rwX,g=rX,o= ${cfg.dataDir}"
        ];
      };
    };

    systemd.services.forgejo = {
      after = lib.optionals (config.impermanence.enable or false) [dataDirMountUnit];
      wants = lib.optionals (config.impermanence.enable or false) [dataDirMountUnit];
    };

    systemd.services.forgejo-admin-init = lib.mkIf (cfg.admin.passwordFile != null) {
      description = "Forgejo Administrator Initialization";
      wantedBy = ["multi-user.target"];
      after = ["forgejo.service"];
      wants = ["forgejo.service"];
      partOf = ["forgejo.service"];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      path = with pkgs; [
        cfg.package
        coreutils
        sqlite
        util-linux
      ];
      script = ''
        config='${cfg.dataDir}/custom/conf/app.ini'

        for i in $(seq 1 30); do
          if [ -f '${cfg.dataDir}/data/forgejo.db' ]; then
            break
          fi
          sleep 1
        done

        USER_COUNT=$(${pkgs.util-linux}/bin/runuser -u forgejo -- ${pkgs.sqlite}/bin/sqlite3 '${cfg.dataDir}/data/forgejo.db' "SELECT count(*) FROM user WHERE name = '${cfg.admin.username}';" 2>/dev/null || echo "0")

        if [ "$USER_COUNT" -eq 0 ]; then
          ${pkgs.util-linux}/bin/runuser -u forgejo -- ${cfg.package}/bin/forgejo admin user create \
            --config "$config" \
            --work-path '${cfg.dataDir}' \
            --username "${cfg.admin.username}" \
            --email "${cfg.admin.email}" \
            --admin \
            --must-change-password=false \
            --random-password
        fi

        # Preserve OIDC-linked login_type/login_source once OIDC is enabled; otherwise enforce local password auth
        ${
          if cfg.oidc.enable
          then ''
            ${pkgs.util-linux}/bin/runuser -u forgejo -- ${pkgs.sqlite}/bin/sqlite3 '${cfg.dataDir}/data/forgejo.db' \
              "UPDATE user SET is_admin = 1 WHERE name = '${cfg.admin.username}';" 2>/dev/null || true
          ''
          else ''
            ${pkgs.util-linux}/bin/runuser -u forgejo -- ${pkgs.sqlite}/bin/sqlite3 '${cfg.dataDir}/data/forgejo.db' \
              "UPDATE user SET login_type = 0, login_source = 0, is_admin = 1 WHERE name = '${cfg.admin.username}';" 2>/dev/null || true
          ''
        }

        # Clean up obsolete PAM login source if present
        ${pkgs.util-linux}/bin/runuser -u forgejo -- ${pkgs.sqlite}/bin/sqlite3 '${cfg.dataDir}/data/forgejo.db' \
          "DELETE FROM login_source WHERE type = 4;" 2>/dev/null || true

        LOGIN_TYPE=$(${pkgs.util-linux}/bin/runuser -u forgejo -- ${pkgs.sqlite}/bin/sqlite3 '${cfg.dataDir}/data/forgejo.db' \
          "SELECT login_type FROM user WHERE name = '${cfg.admin.username}' LIMIT 1;" 2>/dev/null || echo "0")

        if [ "$LOGIN_TYPE" = "0" ] && [ -s '${cfg.admin.passwordFile}' ]; then
          PASS="$(tr -d '\r\n' < '${cfg.admin.passwordFile}')"
          ${pkgs.util-linux}/bin/runuser -u forgejo -- ${cfg.package}/bin/forgejo admin user change-password \
            --config "$config" \
            --work-path '${cfg.dataDir}' \
            --username "${cfg.admin.username}" \
            --password "$PASS"
        fi

        ${pkgs.util-linux}/bin/runuser -u forgejo -- ${pkgs.sqlite}/bin/sqlite3 '${cfg.dataDir}/data/forgejo.db' \
          "UPDATE user SET must_change_password = 0 WHERE name = '${cfg.admin.username}';" 2>/dev/null || true
      '';
    };

    systemd.services.forgejo-oidc-init = lib.mkIf cfg.oidc.enable {
      description = "Provision Authelia OIDC authentication source in Forgejo";
      wantedBy = ["multi-user.target"];
      after =
        [
          "forgejo.service"
          "forgejo-admin-init.service"
          "authelia-main.service"
          "caddy.service"
        ]
        ++ lib.optional (config ? age) "agenix.service";
      wants = [
        "forgejo.service"
        "authelia-main.service"
        "caddy.service"
      ];
      partOf = ["forgejo.service"];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      path = with pkgs; [
        cfg.package
        coreutils
        curl
        sqlite
        util-linux
      ];
      script = ''
        set -euo pipefail
        config='${cfg.dataDir}/custom/conf/app.ini'

        for i in $(seq 1 60); do
          if curl -fsS --max-time 3 '${cfg.oidc.autoDiscoverUrl}' >/dev/null 2>&1; then
            break
          fi
          if [ "$i" -eq 60 ]; then
            echo "Timed out waiting for OIDC discovery URL ${cfg.oidc.autoDiscoverUrl}" >&2
            exit 1
          fi
          sleep 3
        done

        SECRET="$(tr -d '\r\n' < '${toString cfg.oidc.clientSecretFile}')"
        if [ -z "$SECRET" ]; then
          echo "Forgejo OIDC clientSecretFile is empty" >&2
          exit 1
        fi

        AUTH_ID=$(${pkgs.util-linux}/bin/runuser -u forgejo -- ${pkgs.sqlite}/bin/sqlite3 '${cfg.dataDir}/data/forgejo.db' \
          "SELECT id FROM login_source WHERE name = '${cfg.oidc.providerName}' LIMIT 1;" 2>/dev/null || true)

        if [ -z "$AUTH_ID" ]; then
          ${pkgs.util-linux}/bin/runuser -u forgejo -- ${cfg.package}/bin/forgejo admin auth add-oauth \
            --config "$config" \
            --work-path '${cfg.dataDir}' \
            --provider=openidConnect \
            --name="${cfg.oidc.providerName}" \
            --key="${cfg.oidc.clientId}" \
            --secret="$SECRET" \
            --auto-discover-url="${cfg.oidc.autoDiscoverUrl}" \
            ${oidcAuthArgs}
        else
          ${pkgs.util-linux}/bin/runuser -u forgejo -- ${cfg.package}/bin/forgejo admin auth update-oauth \
            --config "$config" \
            --work-path '${cfg.dataDir}' \
            --id="$AUTH_ID" \
            --provider=openidConnect \
            --name="${cfg.oidc.providerName}" \
            --key="${cfg.oidc.clientId}" \
            --secret="$SECRET" \
            --auto-discover-url="${cfg.oidc.autoDiscoverUrl}" \
            ${oidcAuthArgs}
        fi

        # Forgejo's `update-oauth` CLI ignores `--skip-local-2fa`, so enforce SkipLocalTwoFA in SQLite
        ${pkgs.util-linux}/bin/runuser -u forgejo -- ${pkgs.sqlite}/bin/sqlite3 '${cfg.dataDir}/data/forgejo.db' \
          "UPDATE login_source SET cfg = json_set(cfg, '\$.SkipLocalTwoFA', json('${lib.boolToString cfg.oidc.skipLocal2fa}')) WHERE name = '${cfg.oidc.providerName}';"
      '';
    };

    # 3. Forgejo Actions Runner Daemon (dedicated non-root user)
    users.users.forgejo-runner = lib.mkIf cfg.runner.enable {
      isSystemUser = true;
      group = "forgejo-runner";
      extraGroups = lib.optional useDockerRunner "podman";
      home = "/var/lib/forgejo-runner";
      description = "Forgejo Actions Runner service user";
    };

    users.groups.forgejo-runner = lib.mkIf cfg.runner.enable {};

    systemd.services.forgejo-runner = lib.mkIf cfg.runner.enable {
      description = "Forgejo Actions Runner";
      wantedBy = ["multi-user.target"];
      after =
        ["network.target" "forgejo.service"]
        ++ lib.optional useDockerRunner "podman.socket"
        ++ lib.optionals (config.impermanence.enable or false) [
          "var-lib-forgejo-runner.mount"
          dataDirMountUnit
        ];
      wants =
        ["forgejo.service"]
        ++ lib.optionals (config.impermanence.enable or false) ["var-lib-forgejo-runner.mount"];
      path = with pkgs; [
        bash
        coreutils
        curl
        gawk
        git
        gnugrep
        gnused
        jq
        nix
        podman
        util-linux
        cfg.package
        pkgs.forgejo-runner
      ];
      environment = {
        HOME = "/var/lib/forgejo-runner";
        DOCKER_HOST = "unix:///run/podman/podman.sock";
      };
      serviceConfig = {
        Type = "simple";
        User = "forgejo-runner";
        Group = "forgejo-runner";
        WorkingDirectory = "/var/lib/forgejo-runner";
        StateDirectory = "forgejo-runner";
        StateDirectoryMode = "0750";
        Restart = "always";
        RestartSec = "10s";
        ExecStartPre =
          "+"
          + (pkgs.writeShellScript "forgejo-runner-setup" ''
            set -euo pipefail
            STATE_DIR="/var/lib/forgejo-runner"
            CONFIG_FILE="$STATE_DIR/config.yaml"

            if [ ! -f "$CONFIG_FILE" ]; then
              echo "Generating default runner configuration..."
              ${pkgs.forgejo-runner}/bin/forgejo-runner generate-config > "$CONFIG_FILE"
            fi

            if [ ! -f "$STATE_DIR/.runner" ]; then
              echo "Registering Forgejo runner with instance..."
              TOKEN=""
              for i in $(seq 1 30); do
                if TOKEN=$(${pkgs.util-linux}/bin/runuser -u forgejo -- ${cfg.package}/bin/forgejo actions generate-runner-token \
                  --config ${cfg.dataDir}/custom/conf/app.ini \
                  --work-path ${cfg.dataDir} 2>/dev/null | tail -1 | tr -d '\r\n '); then
                  if [ -n "$TOKEN" ] && [ "$TOKEN" != "null" ]; then
                    break
                  fi
                fi
                echo "Waiting for Forgejo database to be ready (attempt $i/30)..."
                sleep 2
              done

              if [ -n "$TOKEN" ] && [ "$TOKEN" != "null" ]; then
                ${pkgs.forgejo-runner}/bin/forgejo-runner register \
                  --no-interactive \
                  --instance "http://127.0.0.1:${toString cfg.port}" \
                  --token "$TOKEN" \
                  --name "${config.networking.hostName}-runner" \
                  --labels "${lib.concatStringsSep "," cfg.runner.labels}" \
                  --config "$CONFIG_FILE"
                echo "Runner registered successfully."
              else
                echo "WARNING: Could not obtain runner registration token."
              fi
            fi

            ${pkgs.coreutils}/bin/chown -R forgejo-runner:forgejo-runner "$STATE_DIR"
          '');
        ExecStart = "${pkgs.forgejo-runner}/bin/forgejo-runner daemon --config /var/lib/forgejo-runner/config.yaml";
      };
    };

    # Enable Podman with Docker socket compatibility when container labels are declared
    virtualisation.podman = lib.mkIf useDockerRunner {
      enable = true;
      dockerSocket.enable = true;
      dockerCompat = true;
    };

    # Open firewall for Git SSH port
    networking.firewall.allowedTCPPorts = [
      cfg.sshPort
    ];

    # Impermanence: persist Forgejo data and runner state across reboots
    impermanence.directories = lib.mkIf (config.impermanence.enable or false) [
      cfg.dataDir
      "/var/lib/forgejo-runner"
    ];

    # Ensure backup directory and state directory permissions exist
    systemd.tmpfiles.rules =
      [
        "d ${cfg.dataDir} 0750 forgejo forgejo -"
        "d ${cfg.dataDir}/custom 0750 forgejo forgejo -"
        "d ${cfg.dataDir}/custom/conf 0750 forgejo forgejo -"
        "d ${cfg.dataDir}/data 0750 forgejo forgejo -"
        "z ${cfg.dataDir} 0750 forgejo forgejo -"
        "d ${cfg.backupDir} 0750 forgejo forgejo -"
      ]
      ++ lib.optional cfg.runner.enable "d /var/lib/forgejo-runner 0750 forgejo-runner forgejo-runner -";

    firefox.publishedBookmarks.Services = [
      {
        name = "forgejo";
        tags = ["forgejo" "services"];
        url = "https://${cfg.domain}";
      }
    ];
  };
}
