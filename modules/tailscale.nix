# Copyright (c) Joel Benway
# SPDX-License-Identifier: MIT
{
  config,
  lib,
  options,
  pkgs,
  ...
}: {
  options.tailscale = {
    enable = lib.mkEnableOption "Enable tailscale.";
    envFile = lib.mkOption {
      type = with lib.types; nullOr (either path str);
      default = null;
      example = "/home/user/.secrets/ts.env";
      description = ''
        Path to an EnvironmentFile containing TS_API_CLIENT_ID,
        TS_API_CLIENT_SECRET and potentially other Tailscale-related
        variables in the future. The file must be in systemd EnvironmentFile
        format (one NAME=value per line, no spaces around =).
      '';
    }; # envFile

    tailnet = lib.mkOption {
      type = lib.types.str;
      default = "gentoo-humboldt.ts.net";
      description = "Tailscale tailnet domain name";
    };

    tags = lib.mkOption {
      type = with lib.types; listOf str;
      default = ["tag:nixos"];
      description = "Tailscale tags to request and advertise";
    };

    ephemeral = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether the Tailscale device should be ephemeral";
    };

    ssh = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Enable Tailscale SSH";
    };

    advertiseExitNode = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to advertise this device as a Tailscale exit node";
    };

    advertiseRoutes = lib.mkOption {
      type = with lib.types; listOf str;
      default = [];
      description = "List of subnet routes (CIDR) to advertise via Tailscale";
    };

    acceptRoutes = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to accept subnet routes advertised by other Tailscale nodes";
    };

    acceptDns = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to accept DNS configuration advertised by Tailscale";
    };
  }; # options.tailscale

  config = lib.mkIf config.tailscale.enable (lib.mkMerge [
    (lib.optionalAttrs (options ? firefox) {
      firefox.bookmarkGroups.Network = [
        {
          name = "Tailscale Admin";
          tags = ["tailscale" "network"];
          url = "https://login.tailscale.com/admin/machines";
        }
      ];
    })

    {
      services.tailscale = {
        enable = true;
        openFirewall = true;
        extraUpFlags =
          [
            "--reset"
            (
              if config.tailscale.acceptRoutes
              then "--accept-routes"
              else "--accept-routes=false"
            )
            (
              if config.tailscale.acceptDns
              then "--accept-dns"
              else "--accept-dns=false"
            )
          ]
          ++ [
            (
              if config.tailscale.ssh
              then "--ssh"
              else "--ssh=false"
            )
          ]
          ++ lib.optional config.tailscale.advertiseExitNode "--advertise-exit-node"
          ++ lib.optional (config.tailscale.advertiseRoutes != []) "--advertise-routes=${lib.concatStringsSep "," config.tailscale.advertiseRoutes}"
          ++ lib.optional (config.tailscale.tags != []) "--advertise-tags=${lib.concatStringsSep "," config.tailscale.tags}";
        extraSetFlags = lib.mkDefault [];
        extraDaemonFlags = lib.mkDefault [];
      }; # services.tailscale

      boot.kernel.sysctl = lib.mkIf (config.tailscale.advertiseRoutes != [] || config.tailscale.advertiseExitNode) {
        "net.ipv4.ip_forward" = true;
        "net.ipv6.conf.all.forwarding" = true;
      };

      systemd.services = {
        tailscaled-authenticate = lib.mkIf (config.tailscale.envFile != null) (let
          cfg = config.services.tailscale;
        in {
          description = "Automatic authentication for Tailscale";
          after = ["tailscaled.service" "network-online.target"] ++ lib.optional (config ? age) "agenix.service";
          wants = ["tailscaled.service" "network-online.target"] ++ lib.optional (config ? age) "agenix.service";
          wantedBy = ["multi-user.target"];
          restartTriggers = [
            (builtins.toJSON cfg.extraUpFlags)
          ];
          serviceConfig = {
            Type = "notify";
            Restart = "on-failure";
            RestartSec = "5s";
          };
          path = [
            cfg.package
            pkgs.jq

            pkgs.curl
          ];
          enableStrictShellChecks = true;
          script =
            # bash
            ''
              getState() {
                tailscale status --json --peers=false | jq -r '.BackendState'
              }

              lastState=""
              while state="$(getState)"; do
                if [[ "$state" != "$lastState" ]]; then
                  # https://github.com/tailscale/tailscale/blob/v1.72.1/ipn/backend.go#L24-L32
                  case "$state" in
                    NoState|Stopped)
                      tailscale up ${lib.concatStringsSep " " cfg.extraUpFlags}
                      ;;
                    NeedsLogin)
                      echo "Server needs authentication, creating auth key..."
                      set -a
                      # shellcheck source=/dev/null
                      source "${config.tailscale.envFile}"
                      set +a

                      access_token=$(curl -s --retry 10 --retry-delay 3 --retry-all-errors \
                        -u "$TS_API_CLIENT_ID:$TS_API_CLIENT_SECRET" \
                        -d "grant_type=client_credentials" \
                        "https://api.tailscale.com/api/v2/oauth/token" | jq -r '.access_token')

                      if [[ "$access_token" == "null" || -z "$access_token" ]]; then
                        echo "Failed to get access token"
                        exit 1
                      fi

                      auth_key=$(curl -s --retry 10 --retry-delay 3 --retry-all-errors \
                        -H "Authorization: Bearer $access_token" \
                        -X POST "https://api.tailscale.com/api/v2/tailnet/-/keys" \
                        -d '{
                          "capabilities": {
                            "devices": {
                              "create": {
                                "reusable": false,
                                "ephemeral": ${
                if config.tailscale.ephemeral
                then "true"
                else "false"
              },
                                "preauthorized": true,
                                "tags": ${builtins.toJSON config.tailscale.tags}
                              }
                            }
                          },
                          "expirySeconds": 60
                        }' | jq -r '.key')

                      if [[ "$auth_key" == "null" || -z "$auth_key" ]]; then
                        echo "Failed to create auth key"
                        exit 1
                      fi

                      tailscale up --authkey="$auth_key" ${lib.concatStringsSep " " cfg.extraUpFlags}
                      ;;
                    Running)
                      echo "Tailscale is running, applying current configuration..."
                      tailscale up ${lib.concatStringsSep " " cfg.extraUpFlags}
                      systemd-notify --ready
                      exit 0
                      ;;
                    *)
                      echo "Waiting for Tailscale State (Current: $state)"
                      ;;
                  esac
                fi
                lastState="$state"
                sleep .5
              done
            '';
        }); # tailscaled-authenticate
      }; # systemd.services
    }
  ]); # config
}
