# Copyright (c) Joel Benway
# SPDX-License-Identifier: MIT
{
  config,
  inputs,
  lib,
  ...
}: let
  ports = import (lib.custom.relativeToRoot "data/ports.nix");
  servicesCatalog = import (lib.custom.relativeToRoot "data/services.nix");

  userOpts = {
    name = lib.mkOption {
      type = lib.types.str;
      description = "Username for copyparty account";
    };

    passwordFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "Path to file containing user password (optional when IdP authentication is enabled)";
    };

    canWriteMedia = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether user can write to /media";
    };
  };
in {
  options.copyparty = {
    enable = lib.mkEnableOption "Copyparty file server";

    domain = lib.mkOption {
      type = lib.types.str;
      default = servicesCatalog.copyparty.domain;
      description = "Domain name for copyparty";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = ports.copyparty.internal;
      description = "Port to listen on";
    };

    users = lib.mkOption {
      type = lib.types.listOf (lib.types.submodule {options = userOpts;});
      default = [];
      description = "List of copyparty users";
    };

    idp = {
      enable = lib.mkEnableOption "IdP header authentication for copyparty";

      userHeader = lib.mkOption {
        type = lib.types.str;
        default = "remote-user";
        description = "HTTP header name providing the authenticated username from the reverse proxy";
      };

      groupHeader = lib.mkOption {
        type = lib.types.str;
        default = "remote-groups";
        description = "HTTP header name providing the authenticated user groups from the reverse proxy";
      };

      keyHeaderFile = lib.mkOption {
        type = lib.types.nullOr (lib.types.either lib.types.path lib.types.str);
        default = null;
        description = "Host path to file containing the secret HTTP header name required to trust IdP headers";
      };
    };
  };

  config = let
    cfg = config.copyparty;
    allUsers = map (u: u.name) cfg.users;
    mediaWriters = map (u: u.name) (lib.filter (u: u.canWriteMedia) cfg.users);
    usersWithPasswords = lib.filter (u: u.passwordFile != null) cfg.users;
    idpKeyHeaderContainerPath = "/run/agenix/copyparty-idp-header";
    usersGid = config.users.groups.users.gid;
    nobodyUid = config.users.users.nobody.uid;

    userVolumes = lib.listToAttrs (map (u: let
        userUid = (config.users.users.${u.name} or {}).uid or null;
      in {
        name = "/${u.name}";
        value = {
          path = "/storage/users/${u.name}";
          access.A = [u.name];
          # Keep uploaded files/dirs owned by the host user so Samba (force user) and SSH stay accessible.
          flags =
            {
              gid = usersGid;
              chmod_d = "0700";
              chmod_f = "0600";
            }
            // lib.optionalAttrs (userUid != null) {
              uid = userUid;
            };
        };
      })
      cfg.users);

    userAccounts = lib.listToAttrs (map (u: {
        name = u.name;
        value.passwordFile = u.passwordFile;
      })
      usersWithPasswords);

    userBindMounts = lib.listToAttrs (map (u: {
        name = "/storage/users/${u.name}";
        value = {
          hostPath = "/storage/users/${u.name}";
          isReadOnly = false;
        };
      })
      cfg.users);

    passwordBindMounts = lib.listToAttrs (map (u: {
        name = u.passwordFile;
        value = {
          hostPath = u.passwordFile;
          isReadOnly = true;
        };
      })
      usersWithPasswords);
  in
    lib.mkIf cfg.enable {
      assertions = [
        {
          assertion = !cfg.idp.enable || cfg.idp.keyHeaderFile != null;
          message = "copyparty.idp.keyHeaderFile must be set when copyparty.idp.enable is true.";
        }
        {
          assertion = cfg.idp.enable || lib.all (u: u.passwordFile != null) cfg.users;
          message = "copyparty.users.*.passwordFile must be set for all users when copyparty.idp.enable is false.";
        }
      ];

      # Keep systemd-machined.socket active before container@copyparty or systemd-machined starts,
      # and stop container@copyparty before systemd-machined so D-Bus calls from systemd-nspawn
      # cannot activate systemd-machined.service without its socket during switch-to-configuration.
      systemd.services."container@copyparty" = {
        wants = ["systemd-machined.socket"];
        after = [
          "systemd-machined.service"
          "systemd-machined.socket"
        ];
      };

      systemd.services.systemd-machined.wants = ["systemd-machined.socket"];

      firefox.publishedBookmarks.Services = [
        {
          name = "copyparty";
          tags = ["copyparty" "services"];
          url = "https://${cfg.domain}";
        }
      ];

      containers.copyparty = {
        autoStart = true;

        bindMounts =
          {
            "/storage/public" = {
              hostPath = "/storage/public";
              isReadOnly = false;
            };
            "/storage/media" = {
              hostPath = "/storage/media";
              isReadOnly = false;
            };
          }
          // userBindMounts
          // passwordBindMounts
          // lib.optionalAttrs cfg.idp.enable {
            ${idpKeyHeaderContainerPath} = {
              hostPath = cfg.idp.keyHeaderFile;
              isReadOnly = true;
            };
          };

        config = {pkgs, ...}: {
          imports = [inputs.copyparty.nixosModules.default];

          services.copyparty = {
            enable = true;
            user = "root";
            group = "root";

            accounts = userAccounts;

            settings =
              {
                i = "127.0.0.1";
                p = cfg.port;
                no-reload = true;
                rproxy = 1;
                xff-src = "127.0.0.1,::1";
              }
              // lib.optionalAttrs cfg.idp.enable {
                "idp-h-usr" = cfg.idp.userHeader;
                "idp-h-grp" = cfg.idp.groupHeader;
                "idp-h-key" = "{{idp-header-key}}";
              };

            volumes =
              {
                "/public" = {
                  path = "/storage/public";
                  access =
                    {
                      rw = "*";
                    }
                    // lib.optionalAttrs (allUsers != []) {
                      A = allUsers;
                    };
                  flags = {
                    uid = nobodyUid;
                    gid = usersGid;
                    chmod_d = "2775";
                    chmod_f = "0664";
                  };
                };

                "/media" = {
                  path = "/storage/media";
                  access =
                    {
                      r = "*";
                    }
                    // lib.optionalAttrs (mediaWriters != []) {
                      A = mediaWriters;
                    };
                  flags = {
                    gid = usersGid;
                    chmod_d = "2775";
                    chmod_f = "0664";
                  };
                };
              }
              // userVolumes;
          };

          systemd.services.copyparty = lib.mkIf cfg.idp.enable {
            serviceConfig.BindReadOnlyPaths = [idpKeyHeaderContainerPath];
            preStart = lib.mkAfter ''
              tmp_idp_key="$(${pkgs.coreutils}/bin/mktemp)"
              trap '${pkgs.coreutils}/bin/rm -f "$tmp_idp_key"' EXIT
              ${pkgs.coreutils}/bin/tr -d '\r\n' < ${lib.escapeShellArg idpKeyHeaderContainerPath} > "$tmp_idp_key"
              if [ ! -s "$tmp_idp_key" ]; then
                echo "copyparty idp keyHeaderFile is empty: ${idpKeyHeaderContainerPath}" >&2
                exit 1
              fi
              ${lib.getExe pkgs.replace-secret} '{{idp-header-key}}' "$tmp_idp_key" /run/copyparty/copyparty.conf
            '';
          };

          system.stateVersion = "24.11";
        };
      };
    };
}
