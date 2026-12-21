# Copyright (c) Joel Benway
# SPDX-License-Identifier: MIT
{
  config,
  hostname,
  lib,
  modulesPath,
  pkgs,
  ...
}: let
  fleetNetwork = import (lib.custom.relativeToRoot "data/network.nix");
  ports = import (lib.custom.relativeToRoot "data/ports.nix");
  rawServicesCatalog = import (lib.custom.relativeToRoot "data/services.nix");
  servicesCatalog =
    rawServicesCatalog
    // {
      copyparty =
        rawServicesCatalog.copyparty
        // {
          reverseProxyHeaders = lib.optional copypartyIdpEnabled "{$COPYPARTY_IDP_HEADER} 1";
        };
    };
  serviceList = builtins.attrValues servicesCatalog;
  defaultRedirectSvc = lib.findFirst (s: s.defaultTailscaleRedirect or false) servicesCatalog.copyparty serviceList;
  renderForwardAuthLines = svc: let
    fa = svc.forwardAuth or {};
    requested = fa.enable or false;
    enabled = hasAutheliaCoreSecrets && requested;
    paths = fa.paths or ["*"];
    copyHeaders = fa.copyHeaders or ["Remote-User" "Remote-Groups" "Remote-Email" "Remote-Name"];
    useMatcher = paths != ["*"];
    matcherLines = lib.optionals useMatcher [
      "@authelia_paths {"
      "  path ${lib.concatStringsSep " " paths}"
      "}"
    ];
    targetArg =
      if useMatcher
      then " @authelia_paths"
      else "";
  in
    if requested && !hasAutheliaCoreSecrets
    then matcherLines ++ ["respond${targetArg} 403"]
    else
      lib.optionals enabled (
        matcherLines
        ++ [
          "forward_auth${targetArg} 127.0.0.1:${toString ports.authelia.internal} {"
          "  uri /api/authz/forward-auth"
          "  copy_headers ${lib.concatStringsSep " " copyHeaders}"
          "}"
        ]
      );
  renderCaddyBody = svc: let
    extraLines = lib.filter (line: line != "") (lib.splitString "\n" (svc.extraCaddyConfig or ""));
    authLines = renderForwardAuthLines svc;
    proxyHeaders = svc.reverseProxyHeaders or [];
    proxyLines =
      if proxyHeaders == []
      then ["reverse_proxy 127.0.0.1:${toString svc.internalPort}"]
      else
        [
          "reverse_proxy 127.0.0.1:${toString svc.internalPort} {"
        ]
        ++ map (header: "  header_up ${header}") proxyHeaders
        ++ ["}"];
  in
    lib.concatStringsSep "\n" (map (line: "  ${line}") (authLines ++ extraLines ++ proxyLines));
  renderTailscaleCaddyBody = svc:
    if (svc.tailscaleMode or "proxy") == "redirect"
    then "  redir https://${svc.domain}{uri} 302"
    else renderCaddyBody svc;
  autheliaJwtSecret = lib.custom.relativeToRoot "secrets/authelia-jwt.secret.age";
  autheliaStorageKeySecret = lib.custom.relativeToRoot "secrets/authelia-storage.key.age";
  autheliaSessionSecret = lib.custom.relativeToRoot "secrets/authelia-session.secret.age";
  autheliaOidcHmacSecret = lib.custom.relativeToRoot "secrets/authelia-oidc-hmac.secret.age";
  autheliaOidcIssuerKeySecret = lib.custom.relativeToRoot "secrets/authelia-oidc-issuer.key.age";
  joelAutheliaHashSecret = lib.custom.relativeToRoot "secrets/joel-authelia.hash.age";
  katyAutheliaHashSecret = lib.custom.relativeToRoot "secrets/katy-authelia.hash.age";
  forgejoOidcSecret = lib.custom.relativeToRoot "secrets/forgejo-oidc.secret.age";
  actualOidcSecret = lib.custom.relativeToRoot "secrets/actual-oidc.secret.age";
  actualOidcEnv = lib.custom.relativeToRoot "secrets/actual-oidc.env.age";
  vaultwardenOidcSecret = lib.custom.relativeToRoot "secrets/vaultwarden-oidc.secret.age";
  vaultwardenOidcEnv = lib.custom.relativeToRoot "secrets/vaultwarden-oidc.env.age";
  beszelOidcSecret = lib.custom.relativeToRoot "secrets/beszel-oidc.secret.age";
  jellyfinOidcSecret = lib.custom.relativeToRoot "secrets/jellyfin-oidc.secret.age";
  beszelHubKeySecret = lib.custom.relativeToRoot "secrets/beszel-hub-key.age";
  beszelHubEnvSecret = lib.custom.relativeToRoot "secrets/beszel-hub.env.age";
  beszelHermesEnvSecret = lib.custom.relativeToRoot "secrets/beszel-hermes.env.age";
  ntfyServerEnvSecret = lib.custom.relativeToRoot "secrets/ntfy-server.env.age";
  copypartyIdpHeaderSecret = lib.custom.relativeToRoot "secrets/copyparty-idp-header.age";
  copypartyIdpEnvSecret = lib.custom.relativeToRoot "secrets/copyparty-idp-env.age";
  hasAutheliaCoreSecrets =
    builtins.pathExists autheliaJwtSecret
    && builtins.pathExists autheliaStorageKeySecret
    && builtins.pathExists autheliaSessionSecret
    && builtins.pathExists joelAutheliaHashSecret;
  hasAutheliaOidcSecrets =
    builtins.pathExists autheliaOidcHmacSecret
    && builtins.pathExists autheliaOidcIssuerKeySecret;
  hasKatyAutheliaHash = builtins.pathExists katyAutheliaHashSecret;
  hasForgejoOidcSecret = builtins.pathExists forgejoOidcSecret;
  hasActualOidcSecrets =
    builtins.pathExists actualOidcSecret
    && builtins.pathExists actualOidcEnv;
  actualOidcEnabled = hasAutheliaCoreSecrets && hasAutheliaOidcSecrets && hasActualOidcSecrets;
  hasVaultwardenOidcSecrets =
    builtins.pathExists vaultwardenOidcSecret
    && builtins.pathExists vaultwardenOidcEnv;
  vaultwardenOidcEnabled = hasAutheliaCoreSecrets && hasAutheliaOidcSecrets && hasVaultwardenOidcSecrets;
  hasBeszelOidcSecret = builtins.pathExists beszelOidcSecret;
  beszelOidcEnabled = hasAutheliaCoreSecrets && hasAutheliaOidcSecrets && hasBeszelOidcSecret;
  hasJellyfinOidcSecret = builtins.pathExists jellyfinOidcSecret;
  jellyfinOidcEnabled = hasAutheliaCoreSecrets && hasAutheliaOidcSecrets && hasJellyfinOidcSecret;
  hasBeszelHubKey = builtins.pathExists beszelHubKeySecret;
  hasBeszelHubEnv = builtins.pathExists beszelHubEnvSecret;
  hasBeszelHermesEnv = builtins.pathExists beszelHermesEnvSecret;
  hasNtfyServerEnv = builtins.pathExists ntfyServerEnvSecret;
  hasCopypartyIdpSecrets =
    builtins.pathExists copypartyIdpHeaderSecret
    && builtins.pathExists copypartyIdpEnvSecret;
  copypartyIdpEnabled = hasAutheliaCoreSecrets && hasCopypartyIdpSecrets;
  autheliaRenderSecrets =
    lib.optional hasAutheliaCoreSecrets joelAutheliaHashSecret
    ++ lib.optional (hasAutheliaCoreSecrets && hasKatyAutheliaHash) katyAutheliaHashSecret
    ++ lib.optional (hasAutheliaCoreSecrets && hasAutheliaOidcSecrets && hasForgejoOidcSecret) forgejoOidcSecret
    ++ lib.optional actualOidcEnabled actualOidcSecret
    ++ lib.optional beszelOidcEnabled beszelOidcSecret
    ++ lib.optional vaultwardenOidcEnabled vaultwardenOidcSecret
    ++ lib.optional jellyfinOidcEnabled jellyfinOidcSecret;
  extraCaddyEnvFiles = lib.optional copypartyIdpEnabled "-${toString config.age.secrets.copyparty-idp-env.path}";
in {
  imports = [
    (modulesPath + "/installer/scan/not-detected.nix")
    (lib.custom.relativeToRoot "hardware/quadrom2000.nix")
    (lib.custom.relativeToRoot "hardware/ivybridge.nix")
    ./storage.nix
  ]; # imports

  age.secrets =
    {
      wifi-environment-variables = {
        file = lib.custom.relativeToRoot "secrets/wifi.env.age";
        mode = "600";
        owner = "root";
        group = "users";
      };
      wifi-guest-environment-variables = {
        file = lib.custom.relativeToRoot "secrets/wifi-guest.env.age";
        mode = "600";
        owner = "root";
        group = "users";
      };
      hermes-env = {
        file = lib.custom.relativeToRoot "secrets/hermes.env.age";
        name = "hermes.env";
        mode = "440";
        owner = "root";
        group = "root";
      }; # hermes-env
      cloudflare-api-env = {
        file = lib.custom.relativeToRoot "secrets/cloudflare-api.env.age";
        name = "cloudflare.env";
        mode = "440";
        owner = "caddy";
        group = "caddy";
      };
      zita-cache-priv-key = {
        file = lib.custom.relativeToRoot "secrets/zita-cache-priv-key.age";
        mode = "400";
        owner = "root";
        group = "root";
      };
      vaultwarden-env = {
        file = lib.custom.relativeToRoot "secrets/vaultwarden.env.age";
        name = "vaultwarden.env";
        mode = "400";
        owner = "vaultwarden";
        group = "vaultwarden";
      };
    }
    // lib.optionalAttrs hasBeszelHubKey {
      beszel-hub-key = {
        file = beszelHubKeySecret;
        name = "beszel-hub-key";
        mode = "400";
        owner = "root";
        group = "root";
      };
    }
    // lib.optionalAttrs hasBeszelHubEnv {
      beszel-hub-env = {
        file = beszelHubEnvSecret;
        name = "beszel-hub.env";
        mode = "400";
        owner = "beszel-hub";
        group = "beszel-hub";
      };
    }
    // lib.optionalAttrs hasBeszelHermesEnv {
      beszel-hermes-env = {
        file = beszelHermesEnvSecret;
        name = "beszel-hermes.env";
        mode = "400";
        owner = "hermes";
        group = "hermes";
      };
    }
    // lib.optionalAttrs hasNtfyServerEnv {
      ntfy-server-env = {
        file = ntfyServerEnvSecret;
        name = "ntfy-server.env";
        mode = "400";
        owner = "ntfy-sh";
        group = "ntfy-sh";
      };
    }
    // lib.optionalAttrs hasAutheliaCoreSecrets {
      authelia-jwt-secret = {
        file = autheliaJwtSecret;
        name = "authelia-jwt.secret";
        mode = "400";
        owner = "authelia-main";
        group = "authelia-main";
      };
      authelia-storage-key = {
        file = autheliaStorageKeySecret;
        name = "authelia-storage.key";
        mode = "400";
        owner = "authelia-main";
        group = "authelia-main";
      };
      authelia-session-secret = {
        file = autheliaSessionSecret;
        name = "authelia-session.secret";
        mode = "400";
        owner = "authelia-main";
        group = "authelia-main";
      };
      joel-authelia-hash = {
        file = joelAutheliaHashSecret;
        name = "joel-authelia.hash";
        mode = "400";
        owner = "root";
        group = "root";
      };
    }
    // lib.optionalAttrs hasAutheliaOidcSecrets {
      authelia-oidc-hmac = {
        file = autheliaOidcHmacSecret;
        name = "authelia-oidc-hmac.secret";
        mode = "400";
        owner = "authelia-main";
        group = "authelia-main";
      };
      authelia-oidc-issuer-key = {
        file = autheliaOidcIssuerKeySecret;
        name = "authelia-oidc-issuer.key";
        mode = "400";
        owner = "authelia-main";
        group = "authelia-main";
      };
    }
    // lib.optionalAttrs hasKatyAutheliaHash {
      katy-authelia-hash = {
        file = katyAutheliaHashSecret;
        name = "katy-authelia.hash";
        mode = "400";
        owner = "root";
        group = "root";
      };
    }
    // lib.optionalAttrs hasForgejoOidcSecret {
      forgejo-oidc-secret = {
        file = forgejoOidcSecret;
        name = "forgejo-oidc.secret";
        mode = "440";
        owner = "root";
        group = "forgejo";
      };
    }
    // lib.optionalAttrs hasActualOidcSecrets {
      actual-oidc-secret = {
        file = actualOidcSecret;
        name = "actual-oidc.secret";
        mode = "0400";
        owner = "root";
        group = "root";
      };
      actual-oidc-env = {
        file = actualOidcEnv;
        name = "actual-oidc.env";
        mode = "0400";
        owner = "root";
        group = "root";
      };
    }
    // lib.optionalAttrs hasVaultwardenOidcSecrets {
      vaultwarden-oidc-secret = {
        file = vaultwardenOidcSecret;
        name = "vaultwarden-oidc.secret";
        mode = "0400";
        owner = "root";
        group = "root";
      };
      vaultwarden-oidc-env = {
        file = vaultwardenOidcEnv;
        name = "vaultwarden-oidc.env";
        mode = "0400";
        owner = "vaultwarden";
        group = "vaultwarden";
      };
    }
    // lib.optionalAttrs hasBeszelOidcSecret {
      beszel-oidc-secret = {
        file = beszelOidcSecret;
        name = "beszel-oidc.secret";
        mode = "400";
        owner = "root";
        group = "root";
      };
    }
    // lib.optionalAttrs hasJellyfinOidcSecret {
      jellyfin-oidc-secret = {
        file = jellyfinOidcSecret;
        name = "jellyfin-oidc.secret";
        mode = "0440";
        owner = "root";
        group = "jellyfin";
      };
    }
    // lib.optionalAttrs hasCopypartyIdpSecrets {
      copyparty-idp-header = {
        file = copypartyIdpHeaderSecret;
        name = "copyparty-idp-header";
        mode = "0400";
        owner = "root";
        group = "root";
      };
      copyparty-idp-env = {
        file = copypartyIdpEnvSecret;
        name = "copyparty-idp-env";
        mode = "0440";
        owner = "root";
        group = "caddy";
      };
    }; # age.secrets

  impermanence.directories = [
    "/var/lib/samba"
    "/var/lib/containers"
    "/var/lib/hermes"
    "/var/lib/signal-cli"
    "/var/lib/private/actual"
    "/var/lib/caddy"
  ];

  systemd.tmpfiles.rules = [
    "d /var/lib/private 0700 root root -"
    "z /var/lib/private 0700 root root -"
  ];

  # Impermanence creates parent dirs like /var/lib/private with 0755 when mounting
  # /var/lib/private/actual; systemd requires /var/lib/private to be 0700 for DynamicUser services.
  system.activationScripts.fixVarLibPrivate = lib.stringAfter ["persist-files"] ''
    if [ -d /var/lib/private ]; then
      chmod 0700 /var/lib/private
    fi
  '';

  distributed-builds.enable = true;

  binary-cache.server = {
    enable = true;
    signKeyPath = config.age.secrets.zita-cache-priv-key.path;
  };

  joel = {
    enable = true;
    desktop = false;
  }; # joel

  katy = {
    enable = true;
    desktop = false;
  }; # katy

  networkstack = {
    hostName = hostname;
    wifiHome = false;
    wifiLab = true;
    envFiles = [
      config.age.secrets.wifi-environment-variables.path
      config.age.secrets.wifi-guest-environment-variables.path
    ];
  }; # networkstack

  services.tailscale.extraSetFlags = ["--operator=caddy"];
  systemd.services.tailscaled.environment.TS_PERMIT_CERT_UID = "caddy";

  hermes = {
    enable = true;
    environmentFiles = [
      config.age.secrets.hermes-env.path
    ];
  }; # hermes

  llm = {
    enable = true;
    package = pkgs.llama-cpp-vulkan;
    # Dual Xeon E5-2667 v2: 16 physical cores across 2 NUMA sockets (avoid HT thrashing)
    threads = 16;
    numa = "distribute";
    modelsMax = 1;
    sleepIdleSeconds = 600;
    # Pinned to the Btrfs RAID-1 SSD cache pool: fast reads, stays warm in 128 GB page cache,
    # and avoids waking the 24 TB HDD on Hermes/OpenCode activity or cache GC scans.
    cacheDir = "/mnt/cache/appdata/llama-cpp";
    gpuAccess = true;
    cacheGc = {
      enable = true;
      maxAgeDays = 30;
      maxSizeGB = 45;
    };
  }; # llm

  # Samba Configuration (shares auto-derived from data/shares.nix)
  samba.enable = true;

  copyparty = {
    enable = true;
    idp = lib.mkIf copypartyIdpEnabled {
      enable = true;
      keyHeaderFile = config.age.secrets.copyparty-idp-header.path;
    };
  };

  actual = {
    enable = true;
    hostname = "127.0.0.1";
    oidc = lib.mkIf actualOidcEnabled {
      enable = true;
      clientSecretEnvFile = config.age.secrets.actual-oidc-env.path;
    };
  }; # actual

  jellyfin = {
    enable = true;
    mediaDir = "/storage/media";
    hardwareAcceleration = {
      enable = true;
      type = "nvenc";
      device = "/dev/dri/renderD128";
    };
    oidc = lib.mkIf jellyfinOidcEnabled {
      enable = true;
      clientSecretFile = config.age.secrets.jellyfin-oidc-secret.path;
    };
  }; # jellyfin

  podman.enable = true;

  authelia = lib.mkIf hasAutheliaCoreSecrets {
    enable = true;
    secrets =
      {
        jwtSecretFile = config.age.secrets.authelia-jwt-secret.path;
        storageEncryptionKeyFile = config.age.secrets.authelia-storage-key.path;
        sessionSecretFile = config.age.secrets.authelia-session-secret.path;
      }
      // lib.optionalAttrs hasAutheliaOidcSecrets {
        oidcHmacSecretFile = config.age.secrets.authelia-oidc-hmac.path;
        oidcIssuerPrivateKeyFile = config.age.secrets.authelia-oidc-issuer-key.path;
      };
    users =
      {
        joel = {
          displayName = "Joel Benway";
          email = "joel@benway.me";
          groups = ["admins" "users"];
          passwordHashFile = config.age.secrets.joel-authelia-hash.path;
        };
      }
      // lib.optionalAttrs hasKatyAutheliaHash {
        katy = {
          displayName = "Katy Benway";
          email = "katy@benway.me";
          groups = ["users"];
          passwordHashFile = config.age.secrets.katy-authelia-hash.path;
        };
      };
    oidc = lib.mkIf hasAutheliaOidcSecrets {
      enable = true;
      clients =
        lib.optionals hasForgejoOidcSecret [
          {
            clientId = "forgejo";
            clientName = "Forgejo";
            clientSecretFile = config.age.secrets.forgejo-oidc-secret.path;
            authorizationPolicy = "two_factor";
            redirectUris = ["https://${servicesCatalog.forgejo.domain}/user/oauth2/authelia/callback"];
            extraConfig.consent_mode = "implicit";
          }
        ]
        ++ lib.optionals actualOidcEnabled [
          {
            clientId = "actual";
            clientName = "Actual Budget";
            clientSecretFile = config.age.secrets.actual-oidc-secret.path;
            authorizationPolicy = "two_factor";
            redirectUris = ["https://${servicesCatalog.actual.domain}/openid/callback"];
            scopes = ["openid" "profile" "groups" "email"];
            extraConfig.consent_mode = "implicit";
          }
        ]
        ++ lib.optionals beszelOidcEnabled [
          {
            clientId = "beszel";
            clientName = "Beszel Hub";
            clientSecretFile = config.age.secrets.beszel-oidc-secret.path;
            authorizationPolicy = "two_factor";
            requirePkce = true;
            pkceChallengeMethod = "S256";
            redirectUris = ["https://${servicesCatalog.beszel.domain}/api/oauth2-redirect"];
            scopes = ["openid" "email" "profile"];
            extraConfig.consent_mode = "implicit";
          }
        ]
        ++ lib.optionals vaultwardenOidcEnabled [
          {
            clientId = "vaultwarden";
            clientName = "Vaultwarden";
            clientSecretFile = config.age.secrets.vaultwarden-oidc-secret.path;
            authorizationPolicy = "two_factor";
            requirePkce = true;
            pkceChallengeMethod = "S256";
            redirectUris = ["https://${servicesCatalog.vaultwarden.domain}/identity/connect/oidc-signin"];
            scopes = ["openid" "profile" "email" "offline_access"];
            grantTypes = ["authorization_code" "refresh_token"];
            extraConfig.consent_mode = "implicit";
          }
        ]
        ++ lib.optionals jellyfinOidcEnabled [
          {
            clientId = "jellyfin";
            clientName = "Jellyfin";
            clientSecretFile = config.age.secrets.jellyfin-oidc-secret.path;
            authorizationPolicy = "one_factor";
            tokenEndpointAuthMethod = "client_secret_post";
            redirectUris = ["https://${servicesCatalog.jellyfin.domain}/sso/OID/redirect/authelia"];
            scopes = ["openid" "profile" "email" "groups"];
            extraConfig.consent_mode = "implicit";
          }
        ];
    };
    accessControl = {
      defaultPolicy = "deny";
      rules = [
        {
          domain = servicesCatalog.forgejo.domain;
          policy = "two_factor";
        }
        {
          domain = servicesCatalog.vaultwarden.domain;
          subject = ["group:admins"];
          policy = "two_factor";
        }
        {
          domain = servicesCatalog.copyparty.domain;
          policy = "two_factor";
        }
      ];
    };
  };

  forgejo = {
    enable = true;
    admin.passwordFile = config.age.secrets.joel-passphrase.path;
    oidc = lib.mkIf (hasAutheliaCoreSecrets && hasAutheliaOidcSecrets && hasForgejoOidcSecret) {
      enable = true;
      clientSecretFile = config.age.secrets.forgejo-oidc-secret.path;
    };
  };

  vaultwarden = {
    enable = true;
    environmentFile = config.age.secrets.vaultwarden-env.path;
    oidc = lib.mkIf vaultwardenOidcEnabled {
      enable = true;
      clientSecretEnvFile = config.age.secrets.vaultwarden-oidc-env.path;
    };
  };

  notify = {
    server = lib.mkIf hasNtfyServerEnv {
      enable = true;
      domain = servicesCatalog.ntfy.domain;
      environmentFile = config.age.secrets.ntfy-server-env.path;
      admin.passwordFile = config.age.secrets.joel-passphrase.path;
    };
    client = {
      urls = [
        "http://127.0.0.1:${toString ports.ntfy.internal}"
        "https://${servicesCatalog.ntfy.domain}"
        "https://zita.${config.tailscale.tailnet}:${toString ports.ntfy.tailscale}"
      ];
      onFailureUnits =
        [
          "caddy"
          "beszel-hub"
          "vaultwarden"
          "forgejo"
        ]
        ++ lib.optional hasAutheliaCoreSecrets "authelia-main";
    };
  };

  beszel = {
    agent = {
      gpuCollectors = ["nvidia-smi"];
      extraFilesystems = [
        "/mnt/cache__Cache"
        "/mnt/disk1__Bulk"
      ];
      diskUsageCache = "1h";
    };
    hub = {
      enable = true;
      domain = servicesCatalog.beszel.domain;
      keyFile =
        if hasBeszelHubKey
        then config.age.secrets.beszel-hub-key.path
        else null;
      environmentFile =
        if hasBeszelHubEnv
        then config.age.secrets.beszel-hub-env.path
        else null;
      hermesEnvFile =
        if hasBeszelHermesEnv
        then config.age.secrets.beszel-hermes-env.path
        else null;
      oidc.enable = lib.mkIf beszelOidcEnabled true;
      # Require an explicit Hub account so any Authelia user is not auto-enrolled into fleet telemetry.
      oidc.userCreation = false;
      systems = [
        {
          name = "zita";
          host = "127.0.0.1";
          port = ports.beszel.agent;
        }
        {
          name = "michael";
          host = fleetNetwork.hosts.michael.ip;
          port = ports.beszel.agent;
        }
        {
          name = "francis";
          host = "francis.${config.tailscale.tailnet}";
          port = ports.beszel.agent;
        }
        {
          name = "agnes";
          host = "agnes.${config.tailscale.tailnet}";
          port = ports.beszel.agent;
        }
        {
          name = "jerome";
          host = "jerome.${config.tailscale.tailnet}";
          port = ports.beszel.agent;
        }
      ];
    };
  };

  networking = {
    nameservers = [fleetNetwork.hosts.michael.ip];
    firewall = {
      allowedTCPPorts =
        [
          80
          443
        ]
        ++ (map (svc: svc.tailscalePort) serviceList);
      # Restrict unauthenticated llama-server proxy strictly to Tailscale peers
      interfaces."tailscale0".allowedTCPPorts = [
        ports.llm.tailscale
      ];
    };
  };

  services.avahi = {
    enable = true;
    nssmdns4 = true;
    openFirewall = true;
  };

  systemd.services.avahi-daemon.serviceConfig.ExecStartPre = [
    "+${pkgs.coreutils}/bin/rm -f /run/avahi-daemon/pid"
  ];

  services.caddy = {
    enable = true;
    # Disable the unauthenticated localhost:2019 admin API so local processes cannot
    # read expanded env secrets (e.g. COPYPARTY_IDP_HEADER) or reconfigure Caddy routes.
    # Bound shutdown wait so long-lived streams (ntfy, Vaultwarden, Jellyfin) do not stall restarts.
    globalConfig = ''
      admin off
      grace_period 5s
    '';
    enableReload = false;
    package = pkgs.caddy.withPlugins {
      plugins = ["github.com/caddy-dns/cloudflare@v0.2.4"];
      hash = "sha256-rpvV/CHi6aqTqJbMtoSDuOUIENkhOdXwbOiXtOkJEmw=";
    };
    environmentFile = config.age.secrets.cloudflare-api-env.path;
    extraConfig = ''
      # Skip local port-53 DNS-01 self-checks: michael enforces Pi-hole/Unbound (cache-min-ttl=300s),
      # which caches NXDOMAIN past Caddy's default propagation timeout. Wait 15s for Cloudflare and
      # let Let's Encrypt's authoritative validators verify the TXT record directly.
      (cf_tls) {
        tls {
          dns cloudflare {env.CLOUDFLARE_API_TOKEN}
          propagation_delay 15s
          propagation_timeout -1
        }
      }

      ${lib.concatMapStringsSep "\n" (svc: ''
          ${svc.domain} {
            import cf_tls
          ${renderCaddyBody svc}
          }
        '')
        serviceList}

      ${hostname}.${config.tailscale.tailnet} {
        redir https://${hostname}.${config.tailscale.tailnet}:${toString defaultRedirectSvc.tailscalePort}
      }

      ${lib.concatMapStringsSep "\n" (svc: ''
          ${hostname}.${config.tailscale.tailnet}:${toString svc.tailscalePort} {
          ${renderTailscaleCaddyBody svc}
          }
        '')
        serviceList}

      ${hostname}.${config.tailscale.tailnet}:${toString ports.llm.tailscale} {
        reverse_proxy 127.0.0.1:${toString ports.llm.internal}
      }
    '';
  };

  systemd.services.caddy = {
    after = ["tailscaled-set.service"];
    wants = ["tailscaled-set.service"];
    environment = lib.mkIf copypartyIdpEnabled {
      # Fallback when the optional env file below is unavailable; EnvironmentFile overrides it.
      COPYPARTY_IDP_HEADER = "X-Idp-Unavailable";
    };
    restartTriggers = lib.optionals copypartyIdpEnabled [
      copypartyIdpHeaderSecret
      copypartyIdpEnvSecret
    ];
    serviceConfig.EnvironmentFile = lib.mkIf (extraCaddyEnvFiles != []) (lib.mkAfter extraCaddyEnvFiles);
  };

  systemd.services."container@copyparty".restartTriggers = lib.optionals copypartyIdpEnabled [
    copypartyIdpHeaderSecret
    copypartyIdpEnvSecret
  ];

  systemd.services.jellyfin.restartTriggers = lib.optionals jellyfinOidcEnabled [
    jellyfinOidcSecret
  ];

  systemd.services.actual.restartTriggers = lib.optionals actualOidcEnabled [
    actualOidcEnv
  ];

  systemd.services.vaultwarden.restartTriggers = lib.optionals vaultwardenOidcEnabled [
    vaultwardenOidcEnv
  ];

  # Re-render user hashes and OIDC client digests and restart Authelia when any rendered secret rotates.
  systemd.services.authelia-main-render.restartTriggers = autheliaRenderSecrets;
  systemd.services.authelia-main.restartTriggers = autheliaRenderSecrets;

  boot = {
    extraModulePackages = [];
    initrd = {
      availableKernelModules = [
        "xhci_pci"
        "ahci"
        "nvme"
        "usb_storage"
        "uas"
        "usbhid"
        "sd_mod"
        "rtsx_pci_sdmmc"
        "isci" # Intel C600 SAS/SATA SCU controller for internal drive bays on HP Z620
        "mpt3sas"
        "mpt2sas"
        "e1000e" # Intel 82579LM & 82574L Gigabit Ethernet for HP Z620
      ];
      kernelModules = ["e1000e"];
      network = {
        enable = true;
        ssh = {
          enable = true;
          port = ports.initrdSsh.ssh;
          authorizedKeys = [
            (import (lib.custom.relativeToRoot "data/keys.nix")).hosts.michael
            (import (lib.custom.relativeToRoot "data/keys.nix")).users.joel
          ];
          hostKeys = ["/persist/etc/ssh/initrd_host_ed25519_key"];
          ignoreEmptyHostKeys = true;
        };
      };
      systemd.network = {
        enable = true;
        networks."10-lan" = {
          matchConfig.Name = "en* eth*";
          networkConfig = {
            Address = "${fleetNetwork.hosts.zita.ip}/24";
            Gateway = fleetNetwork.hosts.michael.ip;
            DNS = [fleetNetwork.hosts.michael.ip];
          };
        };
      };
    }; # initrd
    kernelModules = [];
    kernelParams = [
      "intel_iommu=on"
    ];
    loader = {
      systemd-boot.enable = true;
      efi.canTouchEfiVariables = true;
    }; # loader
  }; # boot

  disko.devices = (import ./disks.nix {inherit lib;}).disko.devices;

  auto-update = {
    enable = true;
    dates = "*-*-* 05:00:00";
    randomizedDelaySec = "5m";
    gitMirror.enable = true;
    cacheWarmer = {
      enable = true;
      hosts = ["michael" "francis" "agnes" "jerome"];
    };
    canary.services =
      [
        "harmonia.socket"
        "caddy"
        "samba-smbd"
        "container@copyparty"
        "hermes-agent"
        "llama-cpp"
        "smartd"
        "forgejo"
        "vaultwarden"
        "beszel-hub"
      ]
      ++ lib.optional hasNtfyServerEnv "ntfy-sh"
      ++ lib.optional hasAutheliaCoreSecrets "authelia-main";
    # Zita uses initrd SSH unlock from Michael (no TPM 2.0); let Michael unlock Zita on scheduled reboots
    reboot = {
      enable = true;
      window = "03:00";
    };
  };
}
