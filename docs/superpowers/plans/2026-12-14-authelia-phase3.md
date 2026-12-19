# Authelia SSO Phase 3 Rollout Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Integrate the remaining self-hosted services on `zita` (`vaultwarden`, `copyparty`, `actual`, `beszel`, `jellyfin`) with Authelia SSO, single-origin `*.benway.me` redirects, and `forward_auth` while keeping `ntfy`, `harmonia`, `llm`, `beszel-query`, Bitwarden clients, and TV/mobile Jellyfin clients working seamlessly.

**Architecture:** Extend Caddy rendering in `hosts/zita/default.nix` (`reverseProxyHeaders`, `forwardAuth` path matchers, `tailscaleMode = "redirect"` for all browser services, and `EnvironmentFile` list on Caddy), then integrate each service incrementally behind `builtins.pathExists` `agenix` secret guards so CI and un-provisioned hosts continue evaluating cleanly. Copyparty uses Caddy `forward_auth` + a secret `{$COPYPARTY_IDP_HEADER}` header name passed to `--idp-h-key`; Actual, Beszel, Vaultwarden, and Jellyfin use native OIDC (`consent_mode = "implicit"`).

**Tech Stack:** NixOS (`nixpkgs` unstable), Authelia `4.39.28`, Caddy `2.11.9`, Copyparty `1.20.26`, Actual Server `26.12.0`, Beszel Hub (PocketBase), Vaultwarden `1.37.5`, Jellyfin + `jellyfin-plugin-sso`, `agenix`, `alejandra`, `statix`, `nix flake check`.

**Spec:** `docs/superpowers/specs/2026-12-12-authelia-sso-design.md`

## Global Constraints

- **No IP-based auth bypasses:** Because `michael` masquerades `tailscale0 -> skylab` (`hosts/michael/routing.nix`), `zita` sees remote Tailscale peers as `192.168.77.1`. Keep `accessControl.defaultPolicy = "deny"` with domain-based rules only.
- **Single-origin cookie & redirect enforcement:** Never leave a `forward_auth`-protected domain (`vault.benway.me/admin*`, `files.benway.me`) exposed on `zita.<tailnet>:<tailscalePort>` with `tailscaleMode = "proxy"`. Switch each browser service to `tailscaleMode = "redirect"` in `data/services.nix` in the same deploy.
- **Keep machine/native clients working:**
  - `ntfy` stays `tailscaleMode = "proxy"` with no `forwardAuth`.
  - `vaultwarden` uses `forward_auth` only on `/admin*` (never `/`, which would break Bitwarden browser extensions, mobile apps, and WebSockets).
  - `beszel` keeps password auth enabled (`DISABLE_PASSWORD_AUTH` unset/`false`) so `pkgs/beszel-query/beszel_query.py` and Hermes keep authenticating with `beszel-hermes.env`.
  - `jellyfin` uses `jellyfin-plugin-sso` (never Caddy `forward_auth`) so TV/mobile/casting clients continue using native accounts / Quick Connect.
- **No secrets in `/nix/store`:** All OIDC client secrets, `COPYPARTY_IDP_HEADER`, and `SSO-Auth.xml` credentials must be loaded at runtime from `agenix` (`/run/agenix/...`) and guarded with `builtins.pathExists` + literal `secrets/<filename>` paths in `hosts/zita/default.nix` for CI placeholder compatibility.
- **Lint & evaluation gate:** Every task must pass `alejandra --check .`, `statix check .`, `nix flake check --show-trace`, and `nix eval ".#nixosConfigurations.zita.config.system.build.toplevel.drvPath"`.

## Review Focus

- **Copyparty `--idp-h-key` takes a header *name*, not a header *value*:** Copyparty requires the reverse proxy to send a secret HTTP header *name* (e.g., `{$COPYPARTY_IDP_HEADER}: 1`) and `--idp-h-key <that-header-name>`. In Caddyfile, `{env.VAR}` only expands in header values, whereas `{$VAR}` expands in header names at Caddy startup from `EnvironmentFile`.
- **Caddy `services.caddy.environmentFile` is `nullOr path` (single file):** Append additional env files via `systemd.services.caddy.serviceConfig.EnvironmentFile` (`lib.mkAfter`), rather than passing a list to `services.caddy.environmentFile`.
- **Actual Budget existing `account.sqlite` transition:** `modules/actual.nix` currently forces `password`-only in `preStart` (`INSERT INTO auth ... password ... active = 1`), and `actual-server` checks `countUsersWithUserName === 0` during OpenID bootstrap (`loginWithOpenIdSetup` prompts for the existing server password if `password` is still active). Back up `/var/lib/private/actual` before switching and verify `joel` retains budget ownership.
- **Jellyfin `jellyfin-plugin-sso` not in `nixpkgs`:** Package `jellyfin-plugin-sso` under `pkgs/jellyfin-plugin-sso` and symlink/install the DLL cleanly into `${cfg.dataDir}/plugins/SSO-Auth` while rendering `SSO-Auth.xml` at runtime in `preStart` (`0600 jellyfin:jellyfin`) so the OIDC client secret stays out of `/nix/store`.
- **Add `katy` to `authelia.users`:** Guard `secrets/katy-authelia.hash.age` with `hasKatyAutheliaHash = builtins.pathExists katyAutheliaHashSecret;` (so existing Authelia stays active until the hash is committed) and register `authelia.users.katy` in `hosts/zita/default.nix` with group `users`.

---

### Task 1: Extend Caddy `forward_auth` / `reverse_proxy` header rendering and Tailscale redirects (`data/services.nix`, `hosts/zita/default.nix`)

**Files:**
- Modify: `data/services.nix:6-46`
- Modify: `hosts/zita/default.nix:16-52,351-360,486-522`

**Interfaces:**
- Consumes: `servicesCatalog.<name>` optional fields `tailscaleMode` (`"proxy"` | `"redirect"`), `forwardAuth` (`{ enable, paths, copyHeaders }`), and `reverseProxyHeaders` (`listOf str`, emitted inside `reverse_proxy ... { header_up ... }`).
- Produces: Canonical `https://*.benway.me` redirects for `copyparty`, `actual`, `beszel`, `vaultwarden`, and `jellyfin` (keeping `ntfy` at `"proxy"`), plus `forward_auth` on `vault.benway.me/admin*` and `accessControl.rules` in `hosts/zita/default.nix`.

- [ ] **Step 1: Enable `tailscaleMode = "redirect"` and Vaultwarden `/admin*` `forwardAuth` in `data/services.nix`**

Update `data/services.nix`:
- Set `tailscaleMode = "redirect";` on `copyparty`, `actual`, `jellyfin`, `vaultwarden`, and `beszel` (leave `ntfy` untouched so `:2587` stays `"proxy"`).
- On `vaultwarden`, add:
  ```nix
  forwardAuth = {
    enable = true;
    paths = ["/admin*"];
  };
  ```

- [ ] **Step 2: Extend `renderCaddyBody` and `services.caddy` in `hosts/zita/default.nix`**

In `hosts/zita/default.nix`:
- Extend `renderCaddyBody` so when `(svc.reverseProxyHeaders or []) != []`, it emits:
  ```caddy
  reverse_proxy 127.0.0.1:${toString svc.internalPort} {
    header_up ...
  }
  ```
  and otherwise keeps `reverse_proxy 127.0.0.1:${toString svc.internalPort}`.
- Support optional extra Caddy `EnvironmentFile` paths via `systemd.services.caddy.serviceConfig.EnvironmentFile = lib.mkAfter ...` (keeping `services.caddy.environmentFile = config.age.secrets.cloudflare-api-env.path;` as the primary env file).
- Add `accessControl.rules` entries in `hosts/zita/default.nix` for `servicesCatalog.vaultwarden.domain` (`policy = "two_factor"`) and `servicesCatalog.copyparty.domain` (`policy = "two_factor"`).
- Add guarded `katy-authelia-hash` (`secrets/katy-authelia.hash.age`, `0400 root:root`) and `authelia.users.katy` (`lib.optionalAttrs hasKatyAutheliaHash`) in `hosts/zita/default.nix`.

- [ ] **Step 3: Verify Caddyfile rendering with `caddy adapt` and run Nix checks**

Run:
```bash
alejandra --check data/services.nix hosts/zita/default.nix
statix check data/services.nix hosts/zita/default.nix
nix flake check --show-trace
nix eval --raw .#nixosConfigurations.zita.config.services.caddy.extraConfig
```
Expected: Caddyfile contains `redir https://<domain>{uri} 302` for all browser services, `forward_auth @authelia_paths 127.0.0.1:9091` on `vault.benway.me`, and `reverse_proxy` preserved on `ntfy` (`:2587`).

- [ ] **Step 4: Commit Task 1**

```bash
git add data/services.nix hosts/zita/default.nix
git commit -m "feat(caddy,data): enable tailscale redirects and Vaultwarden /admin forward_auth"
```

---

### Task 2: Integrate Copyparty with `forward_auth` and IdP Headers (`modules/copyparty.nix`, `data/services.nix`, `hosts/zita/default.nix`)

**Files:**
- Modify: `modules/copyparty.nix:12-172`
- Modify: `data/services.nix:7-12`
- Modify: `hosts/zita/default.nix:53-76,163-218,300,480-522`

**Interfaces:**
- Consumes: `renderCaddyBody` `reverseProxyHeaders` and `systemd.services.caddy.serviceConfig.EnvironmentFile` from Task 1; Authelia headers `Remote-User` and `Remote-Groups`.
- Produces: `copyparty.idp` option submodule (`enable`, `userHeader`, `groupHeader`, `keyHeaderFile`), nullable `copyparty.users.*.passwordFile`, and `copyparty-idp-header.age` / `copyparty-idp-env.age` secrets.

- [ ] **Step 1: Add `options.copyparty.idp` and nullable `passwordFile` in `modules/copyparty.nix`**

In `modules/copyparty.nix`:
- Allow `userOpts.passwordFile` to be `nullOr path` (`default = null`) so IdP-authenticated users can omit local passwords while still keeping `/<user>`, `/public`, and `/media` volume ACLs (and keep passworded WebDAV/legacy accounts like `katy` working if needed).
- Add `idp` submodule:
  - `enable` (`bool`, default `false`)
  - `userHeader` (`str`, default `"remote-user"`)
  - `groupHeader` (`str`, default `"remote-groups"`)
  - `keyHeaderFile` (`nullOr (either path str)`, default `null`, host path to file containing the secret HTTP header name, e.g. `X-Idp-<hex>`)
- When `cfg.idp.enable`:
  - Assert `cfg.idp.keyHeaderFile != null`.
  - Bind-mount `cfg.idp.keyHeaderFile` read-only into `containers.copyparty` (e.g., `/run/agenix/copyparty-idp-header`), set `services.copyparty.settings = { "idp-h-usr" = cfg.idp.userHeader; "idp-h-grp" = cfg.idp.groupHeader; "idp-h-key" = "{{idp-header-key}}"; }` (or `globalExtraConfig`), and substitute `{{idp-header-key}}` in `systemd.services.copyparty.preStart = lib.mkAfter ...` inside the container (`tr -d '\r\n'` or `replace-secret` on `/run/copyparty/copyparty.conf`) before `copyparty -c /run/copyparty/copyparty.conf` starts.
  - Ensure `userVolumes` (`/<name>`), `/public`, and `/media` ACLs continue granting access to all `cfg.users` (including `passwordFile == null`), and guard `accounts` / `passwordBindMounts` to users with `passwordFile != null` (verifying during live test whether `[accounts]` needs a dummy/unusable password or omits IdP-only users).

- [ ] **Step 2: Wire `files.benway.me` `forward_auth` and Caddy `COPYPARTY_IDP_HEADER` on `zita`**

- Add guarded secrets in `hosts/zita/default.nix`:
  - `secrets/copyparty-idp-header.age` (`mode = "0400"; owner = "root"; group = "root";`) — contains `X-Idp-<32-hex>`.
  - `secrets/copyparty-idp-env.age` (`mode = "0440"; owner = "root"; group = "caddy";`) — contains `COPYPARTY_IDP_HEADER=X-Idp-<32-hex>`.
- On `data/services.nix` `copyparty`, add `forwardAuth.enable = true;` (gated cleanly or matched with `reverseProxyHeaders = ["{$COPYPARTY_IDP_HEADER} 1"];` when `hasCopypartyIdpSecrets` is true—keep `forwardAuth` / `reverseProxyHeaders` consistent with `hosts/zita/default.nix` guards so `zita` evaluates cleanly before secrets exist).
- Enable `copyparty.idp` in `hosts/zita/default.nix` when `hasCopypartyIdpSecrets && hasAutheliaCoreSecrets` (`users/common/default.nix` already populates `copyparty.users` for `joel` and `katy` with `/joel`, `/katy`, `/public`, and `/media` ACLs).

- [ ] **Step 3: Verify `copyparty` container config and Caddy header injection**

Run:
```bash
alejandra --check modules/copyparty.nix data/services.nix hosts/zita/default.nix
statix check modules/copyparty.nix data/services.nix hosts/zita/default.nix
nix flake check --show-trace
nix eval ".#nixosConfigurations.zita.config.system.build.toplevel.drvPath"
```
Live check after deploy:
- `https://files.benway.me` redirects to `https://auth.benway.me` and logs in as `joel` with `/joel`, `/public`, and `/media` write access.
- Direct spoof test on `zita` (`curl -i -H "Remote-User: joel" http://127.0.0.1:3920/joel/`) is rejected because the secret `{$COPYPARTY_IDP_HEADER}` header is absent.

- [ ] **Step 4: Commit Task 2**

```bash
git add modules/copyparty.nix data/services.nix hosts/zita/default.nix
git commit -m "feat(copyparty): integrate Authelia forward_auth with secret IdP header"
```

---

### Task 3: Integrate Actual Budget OIDC (`modules/actual.nix`, `hosts/zita/default.nix`)

**Files:**
- Modify: `modules/actual.nix:13-75`
- Modify: `hosts/zita/default.nix:53-76,163-218,302-305,340-350`

**Interfaces:**
- Consumes: Authelia OIDC issuer (`https://auth.benway.me`), `servicesCatalog.actual.domain` (`budget.benway.me`).
- Produces: `actual.oidc` option submodule (`enable`, `discoveryUrl`, `clientId`, `clientSecretEnvFile`, `authMethod`), `actual-oidc.env.age` + `actual-oidc.secret.age` (or single env + secret extraction), and `actual` OIDC client registration in `authelia.oidc.clients`.

- [ ] **Step 1: Add `options.actual.oidc` and update `preStart` in `modules/actual.nix`**

In `modules/actual.nix`:
- Add `oidc` submodule:
  - `enable` (`bool`, default `false`)
  - `discoveryUrl` (`str`, default `"https://${servicesCatalog.authelia.domain}"`)
  - `clientId` (`str`, default `"actual"`)
  - `clientSecretEnvFile` (`nullOr (either path str)`, default `null`, systemd `EnvironmentFile` containing `ACTUAL_OPENID_CLIENT_SECRET=...`)
  - `authMethod` (`enum ["openid" "oauth2"]`, default `"oauth2"`)
- Add assertion when `cfg.oidc.enable`: `cfg.oidc.clientSecretEnvFile != null`.
- Update `services.actual.settings`:
  - When `cfg.oidc.enable`:
    - `loginMethod = "openid";`
    - `allowedLoginMethods = ["openid" "password"];` (or `["openid"]` once transition verified; keeping `"password"` initially allows Actual's `loginWithOpenIdSetup` password verification if needed)
    - `openId = { discoveryURL = cfg.oidc.discoveryUrl; client_id = cfg.oidc.clientId; server_hostname = "https://${servicesCatalog.actual.domain}"; authMethod = cfg.oidc.authMethod; };`
  - Pass `systemd.services.actual.serviceConfig.EnvironmentFile = lib.mkIf cfg.oidc.enable [cfg.oidc.clientSecretEnvFile];` (since `services.actual` runs with `DynamicUser = true`, systemd reads `ACTUAL_OPENID_CLIENT_SECRET` as PID 1).
- Update the `preStart` SQLite hook in `modules/actual.nix`:
  - When `cfg.oidc.enable`: disable `header` auth only (`UPDATE auth SET active = 0 WHERE method = 'header';`) and do **not** force `password` active-only over `openid`.

- [ ] **Step 2: Register `actual` OIDC client and wire `actual.oidc` in `hosts/zita/default.nix`**

- Add guarded `actual-oidc-secret` (`secrets/actual-oidc.secret.age`, `0400 root:root` for `authelia-main-render`) and `actual-oidc-env` (`secrets/actual-oidc.env.age`, `0400 root:root` for systemd `EnvironmentFile`).
- Append `actual` client to `authelia.oidc.clients`:
  - `clientId = "actual"`, `clientName = "Actual Budget"`, `authorizationPolicy = "two_factor"`, `redirectUris = ["https://${servicesCatalog.actual.domain}/openid/callback"]`, `scopes = ["openid" "profile" "groups" "email"]`, `extraConfig.consent_mode = "implicit"`.
  - *(Note: verify whether `actual-server` `openid-client` sends PKCE; if `actual-server` does not send `code_challenge`, set `requirePkce = false` on the `actual` client during live verification.)*

- [ ] **Step 3: Verify Nix evaluation and live OIDC transition**

Run:
```bash
alejandra --check modules/actual.nix hosts/zita/default.nix
statix check modules/actual.nix hosts/zita/default.nix
nix flake check --show-trace
```
Live check after deploy (after backing up `/var/lib/private/actual` on `zita` and confirming `joel` already owns the server; if the database is unclaimed, claim ownership via the password-only configuration before enabling OIDC):
- Open `https://budget.benway.me`, complete OIDC login as `joel`, confirm ownership is retained, unlock E2E-encrypted budget, and confirm `Cross-Origin-Resource-Policy: cross-origin` header remains intact.

- [ ] **Step 4: Commit Task 3**

```bash
git add modules/actual.nix hosts/zita/default.nix
git commit -m "feat(actual): integrate Authelia OIDC authentication"
```

---

### Task 4: Integrate Beszel Hub OIDC (`modules/beszel.nix`, `hosts/zita/default.nix`)

**Files:**
- Modify: `modules/beszel.nix:100-167,229-245`
- Modify: `hosts/zita/default.nix:53-76,163-218,340-350,409-424`

**Interfaces:**
- Consumes: Authelia OIDC endpoints (`https://auth.benway.me/api/oidc/{authorization,token,userinfo}`), existing `beszel-hermes.env` API credentials.
- Produces: `beszel.hub.oidc` option submodule (`enable`, `defaultRole`, `userCreation`), `beszel-oidc.secret.age`, and `beszel` OIDC client registration in `authelia.oidc.clients`.

- [ ] **Step 1: Add `hub.oidc` options to `modules/beszel.nix`**

In `modules/beszel.nix`:
- Add under `options.beszel.hub`:
  - `oidc.enable` (`bool`, default `false`)
  - `oidc.userCreation` (`bool`, default `true`)
  - `oidc.defaultUserRole` (`enum ["user" "readonly"]`, default `"user"`)
- When `cfgHub.oidc.enable`:
  - Add to `services.beszel.hub.environment`:
    - `USER_CREATION = lib.boolToString cfgHub.oidc.userCreation;`
    - `OAUTH_DEFAULT_USER_ROLE = cfgHub.oidc.defaultUserRole;`
    - Explicitly preserve password auth (do **not** set `DISABLE_PASSWORD_AUTH = "true"`) so `beszel-query` / Hermes keeps working.

- [ ] **Step 2: Register `beszel` OIDC client in `hosts/zita/default.nix`**

- Add guarded `beszel-oidc-secret` (`secrets/beszel-oidc.secret.age`, `0400 root:root`).
- Append `beszel` client to `authelia.oidc.clients`:
  - `clientId = "beszel"`, `clientName = "Beszel Hub"`, `authorizationPolicy = "two_factor"`, `requirePkce = true`, `pkceChallengeMethod = "S256"`, `redirectUris = ["https://${servicesCatalog.beszel.domain}/api/oauth2-redirect"]`, `scopes = ["openid" "email" "profile"]`, `extraConfig.consent_mode = "implicit"`.
- Enable `beszel.hub.oidc.enable = lib.mkIf (hasAutheliaCoreSecrets && hasAutheliaOidcSecrets && hasBeszelOidcSecret) true;` in `hosts/zita/default.nix`.

- [ ] **Step 3: Verify Nix evaluation, configure PocketBase OIDC, and verify `beszel-query`**

Run:
```bash
alejandra --check modules/beszel.nix hosts/zita/default.nix
statix check modules/beszel.nix hosts/zita/default.nix
nix flake check --show-trace
```
Live check after deploy:
- In Beszel PocketBase admin UI (`https://metrics.benway.me/_/#/settings` -> `users` collection -> OAuth2), configure the OIDC provider (`clientId = "beszel"`, secret from `beszel-oidc.secret.age`, endpoints on `https://auth.benway.me/api/oidc/{authorization,token,userinfo}`).
- Verify browser OIDC login at `https://metrics.benway.me` and verify `beszel-query` continues authenticating against `http://127.0.0.1:8090`.

- [ ] **Step 4: Commit Task 4**

```bash
git add modules/beszel.nix hosts/zita/default.nix
git commit -m "feat(beszel): enable OIDC user provisioning and register Authelia client"
```

---

### Task 5: Integrate Vaultwarden Native OIDC (`modules/vaultwarden.nix`, `hosts/zita/default.nix`)

**Files:**
- Modify: `modules/vaultwarden.nix:12-80`
- Modify: `hosts/zita/default.nix:53-76,163-218,340-350,371-375`

**Interfaces:**
- Consumes: Vaultwarden `/admin*` `forward_auth` and `tailscaleMode = "redirect"` from Task 1; `vaultwarden 1.37.5` `SSO_*` env vars.
- Produces: `vaultwarden.oidc` option submodule (`enable`, `only`, `authority`, `clientId`, `clientSecretEnvFile`, `scopes`, `pkce`), `vaultwarden-oidc.secret.age` + `vaultwarden-oidc.env.age`, and `vaultwarden` OIDC client registration in `authelia.oidc.clients`.

- [ ] **Step 1: Add `options.vaultwarden.oidc` to `modules/vaultwarden.nix`**

In `modules/vaultwarden.nix`:
- Add `oidc` submodule:
  - `enable` (`bool`, default `false`)
  - `only` (`bool`, default `false`, sets `SSO_ONLY`)
  - `authority` (`str`, default `"https://${servicesCatalog.authelia.domain}"`)
  - `clientId` (`str`, default `"vaultwarden"`)
  - `clientSecretEnvFile` (`nullOr (either path str)`, default `null`, systemd `EnvironmentFile` containing `SSO_CLIENT_SECRET=...`)
  - `scopes` (`str`, default `"profile email offline_access"`)
  - `pkce` (`bool`, default `true`)
- Add assertion when `cfg.oidc.enable`: `cfg.oidc.clientSecretEnvFile != null`.
- Update `services.vaultwarden`:
  - `environmentFile = lib.optional (cfg.environmentFile != null) cfg.environmentFile ++ lib.optional (cfg.oidc.enable && cfg.oidc.clientSecretEnvFile != null) cfg.oidc.clientSecretEnvFile;`
  - Merge into `services.vaultwarden.config` when `cfg.oidc.enable`:
    - `SSO_ENABLED = true;`
    - `SSO_ONLY = cfg.oidc.only;`
    - `SSO_AUTHORITY = cfg.oidc.authority;`
    - `SSO_CLIENT_ID = cfg.oidc.clientId;`
    - `SSO_SCOPES = cfg.oidc.scopes;`
    - `SSO_PKCE = cfg.oidc.pkce;`

- [ ] **Step 2: Register `vaultwarden` OIDC client and wire `vaultwarden.oidc` in `hosts/zita/default.nix`**

- Add guarded `vaultwarden-oidc-secret` (`secrets/vaultwarden-oidc.secret.age`, `0400 root:root`) and `vaultwarden-oidc-env` (`secrets/vaultwarden-oidc.env.age`, `0400 vaultwarden:vaultwarden`).
- Append `vaultwarden` client to `authelia.oidc.clients`:
  - `clientId = "vaultwarden"`, `clientName = "Vaultwarden"`, `authorizationPolicy = "two_factor"`, `requirePkce = true`, `pkceChallengeMethod = "S256"`, `redirectUris = ["https://${servicesCatalog.vaultwarden.domain}/identity/connect/oidc-signin"]`, `scopes = ["openid" "profile" "email" "offline_access"]`, `extraConfig.consent_mode = "implicit"`.
- Enable `vaultwarden.oidc` in `hosts/zita/default.nix` when secrets exist.

- [ ] **Step 3: Verify Nix evaluation and live hybrid behavior**

Run:
```bash
alejandra --check modules/vaultwarden.nix hosts/zita/default.nix
statix check modules/vaultwarden.nix hosts/zita/default.nix
nix flake check --show-trace
```
Live check after deploy:
- `https://vault.benway.me/admin` redirects to Authelia `two_factor` before reaching the admin panel.
- `https://vault.benway.me` "Log in with SSO" completes Authelia OIDC + local master password unlock.
- Force-installed Bitwarden Firefox extension continues syncing without disruption.

- [ ] **Step 4: Commit Task 5**

```bash
git add modules/vaultwarden.nix hosts/zita/default.nix
git commit -m "feat(vaultwarden): enable native OIDC SSO alongside /admin forward_auth"
```

---

### Task 6: Package `jellyfin-plugin-sso` and integrate Jellyfin OIDC (`pkgs/jellyfin-plugin-sso`, `modules/jellyfin.nix`, `hosts/zita/default.nix`)

**Files:**
- Create: `pkgs/jellyfin-plugin-sso/default.nix`
- Modify: `modules/jellyfin.nix:13-201`
- Modify: `hosts/zita/default.nix:53-76,163-218,307-315,340-350`

**Interfaces:**
- Consumes: Authelia OIDC endpoints (`https://auth.benway.me`), `servicesCatalog.jellyfin.domain` (`jellyfin.benway.me`).
- Produces: `pkgs/jellyfin-plugin-sso` derivation, `jellyfin.oidc` option submodule (`enable`, `providerName`, `oidEndpoint`, `clientId`, `clientSecretFile`, `scopes`, `adminRoles`), `jellyfin-oidc.secret.age`, and `jellyfin` OIDC client registration in `authelia.oidc.clients`.

- [ ] **Step 1: Package `pkgs/jellyfin-plugin-sso/default.nix`**

Create `pkgs/jellyfin-plugin-sso/default.nix` fetching the pinned upstream release binary (`K0lin/jellyfin-plugin-sso` compatible with `pkgs.jellyfin` version) into `$out/share/jellyfin-plugin-sso` (containing `SSO-Auth.dll`, `meta.json`, etc.). Verify building `nix build .#nixosConfigurations.zita.config.jellyfin.oidc.package` succeeds cleanly.

- [ ] **Step 2: Add `options.jellyfin.oidc` and runtime `SSO-Auth.xml` rendering in `modules/jellyfin.nix`**

In `modules/jellyfin.nix`:
- Add `oidc` submodule:
  - `enable` (`bool`, default `false`)
  - `providerName` (`str`, default `"authelia"`)
  - `oidEndpoint` (`str`, default `"https://${servicesCatalog.authelia.domain}"`)
  - `clientId` (`str`, default `"jellyfin"`)
  - `clientSecretFile` (`nullOr (either path str)`, default `null`)
  - `scopes` (`listOf str`, default `["openid" "profile" "email"]`)
  - `adminRoles` (`listOf str`, default `["admins"]`)
- Add assertion when `cfg.oidc.enable`: `cfg.oidc.clientSecretFile != null`.
- When `cfg.oidc.enable`:
  - In `systemd.services.jellyfin.preStart` (or a `jellyfin-sso-init` pre-start helper running before `jellyfin`), install/sync the plugin DLLs into `${cfg.dataDir}/plugins/SSO-Auth` (`0750 jellyfin:jellyfin`) and render `${cfg.dataDir}/plugins/configurations/SSO-Auth.xml` (`0600 jellyfin:jellyfin`) reading `clientSecretFile` at runtime so the secret never enters `/nix/store`.
  - Ensure `jellyfin.service` orders `after = lib.optional (config ? age) "agenix.service";`.

- [ ] **Step 3: Register `jellyfin` OIDC client and wire `jellyfin.oidc` in `hosts/zita/default.nix`**

- Add guarded `jellyfin-oidc-secret` (`secrets/jellyfin-oidc.secret.age`, `0440 root:jellyfin`).
- Append `jellyfin` client to `authelia.oidc.clients`:
  - `clientId = "jellyfin"`, `clientName = "Jellyfin"`, `authorizationPolicy = "one_factor"`, `tokenEndpointAuthMethod = "client_secret_post"`, `redirectUris = ["https://${servicesCatalog.jellyfin.domain}/sso/OID/redirect/authelia"]`, `scopes = ["openid" "profile" "email"]`, `extraConfig.consent_mode = "implicit"`.
- Enable `jellyfin.oidc` in `hosts/zita/default.nix` when secrets exist.

- [ ] **Step 4: Run full lint, flake check, and host evaluations**

Run:
```bash
alejandra --check .
statix check .
nix flake check --show-trace
for h in agnes francis jerome michael zita; do
  nix eval ".#nixosConfigurations.${h}.config.system.build.toplevel.drvPath"
done
nix eval ".#nixosConfigurations.therese.config.system.build.isoImage.drvPath"
```
Live check after deploy:
- Web login at `https://jellyfin.benway.me/sso/OID/start/authelia` (and Jellyfin login screen button) logs in via Authelia.
- Native TV/mobile Jellyfin clients continue working via local accounts / Quick Connect.

- [ ] **Step 5: Commit Task 6**

```bash
git add pkgs/jellyfin-plugin-sso modules/jellyfin.nix hosts/zita/default.nix
git commit -m "feat(jellyfin): add jellyfin-plugin-sso OIDC integration"
```

---

## Post-Deployment Checklist (Phase 3 Secrets & Verification)

1. **Create and commit `agenix` secrets** in `secrets/` (`agenix-rules.nix` + encrypted `.age` files pushed to `nixos-secrets`, submodule pointer updated in `nixcfg`):
   - `katy-authelia.hash.age` (Argon2id hash generated via `authelia crypto hash generate argon2` for `katy`'s Authelia login)
   - `copyparty-idp-header.age` (`X-Idp-<32-hex>`) and `copyparty-idp-env.age` (`COPYPARTY_IDP_HEADER=X-Idp-<32-hex>`)
   - `actual-oidc.secret.age` and `actual-oidc.env.age` (`ACTUAL_OPENID_CLIENT_SECRET=...`)
   - `beszel-oidc.secret.age`
   - `vaultwarden-oidc.secret.age` and `vaultwarden-oidc.env.age` (`SSO_CLIENT_SECRET=...`)
   - `jellyfin-oidc.secret.age`
2. **Verify `zita` evaluates cleanly** (`nix flake check --show-trace`) and deploy `zita` (no `michael` changes needed since all domains are already in `data/services.nix`).
3. **Verify each service** in order:
   - `vault.benway.me/admin` gated by Authelia `two_factor`; Bitwarden Firefox extension syncs; Vaultwarden SSO login + master password unlock works.
   - `files.benway.me` signs in via `Remote-User` and rejects spoofed direct `http://127.0.0.1:3920` requests lacking `{$COPYPARTY_IDP_HEADER}`.
   - `budget.benway.me` has an existing owner (`joel`) before OIDC is enabled (claim via the password-only configuration first if unclaimed) and completes OIDC login as `joel` with existing budgets and encryption intact.
   - `metrics.benway.me` signs in via PocketBase OIDC and `beszel-query` / Hermes continues querying `http://127.0.0.1:8090`.
   - `jellyfin.benway.me` signs in via OIDC in browser while TV/mobile clients continue using Quick Connect / native accounts.
   - `notify.benway.me` and `zita.<tailnet>:2587` remain exempt and `fleet-notify` continues working.

## Rollback Notes

- **Actual Budget:** An OIDC discovery outage no longer blocks startup; Actual starts after the pre-start wait and password login remains available if the password row exists. To fully revert, deploy the password-only configuration (`actual.oidc.enable = false`) and restore the `/var/lib/private/actual` backup if needed.
- **Jellyfin:** Disabling `jellyfin.oidc.enable` or rolling back to an older generation leaves the plugin, provider configuration, client secret, and generated temp directory on disk. Remove `/var/lib/jellyfin/plugins/SSO-Auth`, `/var/lib/jellyfin/plugins/configurations/SSO-Auth.xml` (or the `authelia` provider entry), and `/var/lib/jellyfin/.jellyfin-sso-tmp` (leave any operator backups in `/var/lib/jellyfin/plugins/configurations` intact), restart `jellyfin`, and remove the `jellyfin` Authelia client registration to stop new token exchanges.
