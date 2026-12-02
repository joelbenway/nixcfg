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
      type = lib.types.path;
      description = "Path to file containing user password";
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
  };

  config = let
    cfg = config.copyparty;
    allUsers = map (u: u.name) cfg.users;
    mediaWriters = map (u: u.name) (lib.filter (u: u.canWriteMedia) cfg.users);

    userVolumes = lib.listToAttrs (map (u: {
        name = "/${u.name}";
        value = {
          path = "/storage/users/${u.name}";
          access.A = [u.name];
        };
      })
      cfg.users);

    userAccounts = lib.listToAttrs (map (u: {
        name = u.name;
        value.passwordFile = u.passwordFile;
      })
      cfg.users);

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
      cfg.users);
  in
    lib.mkIf cfg.enable {
      # Ensure container@copyparty stops before systemd-machined so systemd-nspawn's
      # shutdown unregister D-Bus call does not re-activate systemd-machined.service
      # without its socket during switch-to-configuration.
      systemd.services."container@copyparty".after = [
        "systemd-machined.service"
        "systemd-machined.socket"
      ];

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
          // passwordBindMounts;

        config = {...}: {
          imports = [inputs.copyparty.nixosModules.default];

          services.copyparty = {
            enable = true;
            user = "root";
            group = "root";

            accounts = userAccounts;

            settings = {
              i = "127.0.0.1";
              p = cfg.port;
              no-reload = true;
              rproxy = 1;
              xff-src = "127.0.0.1,::1";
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
                };
              }
              // userVolumes;
          };

          system.stateVersion = "24.11";
        };
      };
    };
}
