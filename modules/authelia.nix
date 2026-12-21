# Copyright (c) Joel Benway
# SPDX-License-Identifier: MIT
{
  config,
  lib,
  pkgs,
  ...
}: let
  fleetNetwork = import (lib.custom.relativeToRoot "data/network.nix");
  ports = import (lib.custom.relativeToRoot "data/ports.nix");
  servicesCatalog = import (lib.custom.relativeToRoot "data/services.nix");
  cfg = config.authelia;

  instanceUnit =
    if cfg.instanceName == ""
    then "authelia"
    else "authelia-${cfg.instanceName}";
  renderUnit = "${instanceUnit}-render";
  runtimeDir = "/run/${instanceUnit}";
  renderedUsersPath = "${runtimeDir}/users.yml";
  renderedOidcPath = "${runtimeDir}/oidc-clients.yml";
  useDeclarativeUsers = cfg.users != {};
  useOidcClients = cfg.oidc.enable && cfg.oidc.clients != [];
  needsRender = useDeclarativeUsers || useOidcClients;

  userOpts = {
    displayName = lib.mkOption {
      type = lib.types.str;
      description = "Display name for the Authelia user.";
    };

    email = lib.mkOption {
      type = lib.types.str;
      description = "Email address for the Authelia user.";
    };

    groups = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [];
      description = "List of Authelia group memberships.";
    };

    passwordHashFile = lib.mkOption {
      type = with lib.types; either path str;
      description = "Path to a file containing a pre-hashed Argon2id password digest ($argon2id$...).";
    };

    disabled = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether the user account is disabled.";
    };
  };

  oidcClientOpts = {
    clientId = lib.mkOption {
      type = lib.types.str;
      description = "OIDC client identifier.";
    };

    clientName = lib.mkOption {
      type = lib.types.str;
      description = "Human-readable OIDC client display name.";
    };

    clientSecretFile = lib.mkOption {
      type = with lib.types; nullOr (either path str);
      default = null;
      description = "Path to plaintext client secret file hashed at runtime with PBKDF2-SHA512 for Authelia.";
    };

    public = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether this is a public OIDC client without a confidential secret.";
    };

    authorizationPolicy = lib.mkOption {
      type = lib.types.enum ["one_factor" "two_factor"];
      default = "two_factor";
      description = "Authelia authorization policy required for this OIDC client.";
    };

    requirePkce = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether PKCE is required for authorization code grants.";
    };

    pkceChallengeMethod = lib.mkOption {
      type = lib.types.str;
      default = "S256";
      description = "Required PKCE challenge method when requirePkce is true.";
    };

    redirectUris = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      description = "Allowed OIDC callback redirect URIs.";
    };

    scopes = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = ["openid" "profile" "email" "groups"];
      description = "Allowed OIDC scopes for this client.";
    };

    responseTypes = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = ["code"];
      description = "Allowed OIDC response types.";
    };

    grantTypes = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = ["authorization_code"];
      description = "Allowed OIDC grant types.";
    };

    tokenEndpointAuthMethod = lib.mkOption {
      type = lib.types.str;
      default = "client_secret_basic";
      description = "Token endpoint authentication method.";
    };

    extraConfig = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = {};
      description = "Additional native Authelia OIDC client keys merged into the client entry.";
    };
  };

  renderSpecJson = builtins.toJSON {
    inherit runtimeDir instanceUnit renderedUsersPath renderedOidcPath;
    autheliaBin = "${cfg.package}/bin/authelia";
    users =
      lib.mapAttrs (username: u: {
        displayname = u.displayName;
        inherit (u) email groups disabled;
        passwordHashFile = toString u.passwordHashFile;
      })
      cfg.users;
    oidcClients =
      map (c:
        {
          client_id = c.clientId;
          client_name = c.clientName;
          public = c.public;
          authorization_policy = c.authorizationPolicy;
          require_pkce = c.requirePkce;
          pkce_challenge_method = c.pkceChallengeMethod;
          redirect_uris = c.redirectUris;
          scopes = c.scopes;
          response_types = c.responseTypes;
          grant_types = c.grantTypes;
          token_endpoint_auth_method = c.tokenEndpointAuthMethod;
          clientSecretFile =
            if c.clientSecretFile != null
            then toString c.clientSecretFile
            else null;
        }
        // c.extraConfig)
      cfg.oidc.clients;
  };

  renderScript = pkgs.writeScriptBin renderUnit ''
    #!${pkgs.python3.withPackages (ps: [ps.pyyaml])}/bin/python3
    import grp
    import json
    import os
    import subprocess
    import sys
    import tempfile
    from pathlib import Path
    import yaml

    spec = json.loads(Path(${builtins.toJSON (pkgs.writeText "${renderUnit}-spec.json" renderSpecJson)}).read_text(encoding="utf-8"))
    out_dir = Path(spec["runtimeDir"])
    gid = grp.getgrnam(spec["instanceUnit"]).gr_gid

    out_dir.mkdir(parents=True, exist_ok=True)
    os.chmod(out_dir, 0o750)
    os.chown(out_dir, 0, gid)

    def write_atomic(target: Path, payload: dict) -> None:
        fd, tmp_name = tempfile.mkstemp(prefix=f".{target.name}.", dir=str(out_dir))
        try:
            os.fchmod(fd, 0o440)
            os.fchown(fd, 0, gid)
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                yaml.safe_dump(payload, fh, default_flow_style=False, sort_keys=False)
            os.replace(tmp_name, target)
        except BaseException:
            try:
                os.unlink(tmp_name)
            except OSError:
                pass
            raise

    users_spec = spec.get("users", {})
    if users_spec:
        rendered_users = {}
        for username, u in users_spec.items():
            pw_hash = Path(u["passwordHashFile"]).read_text(encoding="utf-8").strip()
            if not pw_hash.startswith("$argon2"):
                print(f"{spec['instanceUnit']}: passwordHashFile for {username} must contain an Argon2 digest", file=sys.stderr)
                sys.exit(1)
            rendered_users[username] = {
                "displayname": u["displayname"],
                "email": u["email"],
                "password": pw_hash,
                "groups": u["groups"],
                "disabled": u["disabled"],
            }
        write_atomic(Path(spec["renderedUsersPath"]), {"users": rendered_users})

    oidc_clients = spec.get("oidcClients", [])
    if oidc_clients:
        rendered_clients = []
        for client in oidc_clients:
            entry = {k: v for k, v in client.items() if k != "clientSecretFile"}
            secret_file = client.get("clientSecretFile")
            if secret_file is not None:
                raw_secret = Path(secret_file).read_text(encoding="utf-8").strip()
                if not raw_secret:
                    print(f"{spec['instanceUnit']}: empty clientSecretFile for OIDC client {entry['client_id']}", file=sys.stderr)
                    sys.exit(1)
                res = subprocess.run(
                    [
                        spec["autheliaBin"],
                        "crypto",
                        "hash",
                        "generate",
                        "pbkdf2",
                        "--variant",
                        "sha512",
                        "--iterations",
                        "310000",
                        "--password",
                        raw_secret,
                    ],
                    check=True,
                    capture_output=True,
                    text=True,
                )
                digest = None
                for line in res.stdout.splitlines():
                    if line.startswith("Digest:"):
                        digest = line.split(":", 1)[1].strip()
                        break
                if not digest:
                    print(f"{spec['instanceUnit']}: failed to extract PBKDF2 digest for {entry['client_id']}", file=sys.stderr)
                    sys.exit(1)
                entry["client_secret"] = digest
            rendered_clients.append(entry)
        write_atomic(
            Path(spec["renderedOidcPath"]),
            {"identity_providers": {"oidc": {"clients": rendered_clients}}},
        )
  '';

  baseSettings = {
    theme = "dark";
    default_2fa_method = "webauthn";
    server.address = "tcp://127.0.0.1:${toString cfg.port}";
    log.level = "info";
    totp.issuer = cfg.domain;
    webauthn = {
      display_name = "Benway Homelab";
      enable_passkey_login = false;
    };
    authentication_backend.file = {
      path =
        if useDeclarativeUsers
        then renderedUsersPath
        else toString cfg.usersFile;
      watch = false;
      password.algorithm = "argon2";
    };
    storage.local.path = "${cfg.dataDir}/db.sqlite3";
    notifier.filesystem.filename = "${cfg.dataDir}/notification.txt";
    session.cookies = [
      {
        domain = cfg.cookieDomain;
        authelia_url = "https://${cfg.domain}";
        default_redirection_url = "https://${servicesCatalog.copyparty.domain}";
      }
    ];
    access_control = {
      default_policy = cfg.accessControl.defaultPolicy;
      rules = cfg.accessControl.rules;
    };
  };
in {
  options.authelia = {
    enable = lib.mkEnableOption "Authelia SSO and 2FA identity provider";

    package = lib.mkPackageOption pkgs "authelia" {};

    instanceName = lib.mkOption {
      type = lib.types.str;
      default = "main";
      description = "Authelia instance name passed to services.authelia.instances.";
    };

    domain = lib.mkOption {
      type = lib.types.str;
      default = servicesCatalog.authelia.domain;
      description = "Public/LAN domain name under which Authelia is served.";
    };

    cookieDomain = lib.mkOption {
      type = lib.types.str;
      default = fleetNetwork.domain;
      description = "Parent cookie domain shared across SSO-protected services.";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = ports.authelia.internal;
      description = "Internal loopback HTTP port for Authelia.";
    };

    dataDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/authelia-main";
      description = "Persistent state directory for Authelia SQLite storage and notification log.";
    };

    secrets = {
      jwtSecretFile = lib.mkOption {
        type = with lib.types; nullOr (either path str);
        default = null;
        description = "Path to the agenix file containing the JWT secret.";
      };

      storageEncryptionKeyFile = lib.mkOption {
        type = with lib.types; nullOr (either path str);
        default = null;
        description = "Path to the agenix file containing the storage encryption key.";
      };

      sessionSecretFile = lib.mkOption {
        type = with lib.types; nullOr (either path str);
        default = null;
        description = "Path to the agenix file containing the session secret.";
      };

      oidcHmacSecretFile = lib.mkOption {
        type = with lib.types; nullOr (either path str);
        default = null;
        description = "Path to the agenix file containing the OIDC HMAC secret.";
      };

      oidcIssuerPrivateKeyFile = lib.mkOption {
        type = with lib.types; nullOr (either path str);
        default = null;
        description = "Path to the agenix PEM private key file used for OIDC JWKS signing.";
      };
    };

    usersFile = lib.mkOption {
      type = with lib.types; nullOr (either path str);
      default = null;
      description = "Optional path to a pre-rendered immutable users_database.yml file (used when authelia.users is empty).";
    };

    users = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule {options = userOpts;});
      default = {};
      description = "Declarative immutable Authelia user accounts rendered into runtime users.yml.";
    };

    oidc = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Enable Authelia's OpenID Connect identity provider.";
      };

      clients = lib.mkOption {
        type = lib.types.listOf (lib.types.submodule {options = oidcClientOpts;});
        default = [];
        description = "Declarative OIDC client registrations.";
      };
    };

    accessControl = {
      defaultPolicy = lib.mkOption {
        type = lib.types.enum ["deny" "one_factor" "two_factor"];
        default = "deny";
        description = "Default Authelia access_control policy.";
      };

      rules = lib.mkOption {
        type = lib.types.listOf (lib.types.attrsOf lib.types.anything);
        default = [];
        description = "Ordered list of Authelia access_control rules.";
      };
    };

    extraSettings = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = {};
      description = "Extra Authelia settings deep-merged into services.authelia.instances.<name>.settings.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.secrets.jwtSecretFile != null;
        message = "authelia.secrets.jwtSecretFile must be set when authelia.enable is true.";
      }
      {
        assertion = cfg.secrets.storageEncryptionKeyFile != null;
        message = "authelia.secrets.storageEncryptionKeyFile must be set when authelia.enable is true.";
      }
      {
        assertion = cfg.secrets.sessionSecretFile != null;
        message = "authelia.secrets.sessionSecretFile must be set when authelia.enable is true.";
      }
      {
        assertion = useDeclarativeUsers || (cfg.usersFile != null);
        message = "Either authelia.users or authelia.usersFile must be configured when authelia.enable is true.";
      }
      {
        assertion = !cfg.oidc.enable || (cfg.secrets.oidcHmacSecretFile != null && cfg.secrets.oidcIssuerPrivateKeyFile != null);
        message = "authelia.secrets.oidcHmacSecretFile and oidcIssuerPrivateKeyFile must be set when authelia.oidc.enable is true.";
      }
    ];

    firefox.publishedBookmarks.Services = [
      {
        name = "authelia";
        tags = ["authelia" "sso" "services"];
        url = "https://${cfg.domain}";
      }
    ];

    impermanence.persistentServices.${instanceUnit} = {
      directory = cfg.dataDir;
      user = instanceUnit;
      group = instanceUnit;
      mode = "0700";
    };

    services.authelia.instances.${cfg.instanceName} = {
      enable = true;
      inherit (cfg) package;
      secrets =
        {
          inherit
            (cfg.secrets)
            jwtSecretFile
            storageEncryptionKeyFile
            sessionSecretFile
            ;
        }
        // lib.optionalAttrs cfg.oidc.enable {
          inherit
            (cfg.secrets)
            oidcHmacSecretFile
            oidcIssuerPrivateKeyFile
            ;
        };
      settingsFiles = lib.optional useOidcClients renderedOidcPath;
      settings = lib.recursiveUpdate baseSettings cfg.extraSettings;
    };

    systemd.services.${renderUnit} = lib.mkIf needsRender {
      description = "Render declarative Authelia runtime user and OIDC client YAML";
      after = lib.optional (config ? age) "agenix.service";
      wants = lib.optional (config ? age) "agenix.service";
      serviceConfig = {
        Type = "oneshot";
        User = "root";
        Group = "root";
        ExecStart = "${renderScript}/bin/${renderUnit}";
      };
    };

    systemd.services.${instanceUnit} = {
      after =
        lib.optional needsRender "${renderUnit}.service"
        ++ lib.optional (config ? age) "agenix.service";
      requires = lib.optional needsRender "${renderUnit}.service";
      restartTriggers = lib.optional needsRender renderScript;
      serviceConfig =
        lib.optionalAttrs needsRender {
          ReadOnlyPaths = [runtimeDir];
        }
        // lib.optionalAttrs (cfg.dataDir != "/var/lib/${instanceUnit}") {
          ReadWritePaths = [cfg.dataDir];
        };
    };
  };
}
