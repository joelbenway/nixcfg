# Authelia SSO & Forgejo Pilot Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Deploy a declarative, immutable Authelia identity provider (`auth.benway.me`) on `zita` (Phase 1) and validate OIDC SSO + 2FA end-to-end using Forgejo (`git.benway.me`) as the sole pilot testbed (Phase 2).

**Architecture:** Add `authelia` to `data/ports.nix` and `data/services.nix`, implement `modules/authelia.nix` wrapping nixpkgs `services.authelia.instances.main` with `impermanence.persistentServices`, pre-hashed Argon2id declarative users (`watch = false`), and `agenix`-backed secrets. Extend Caddy rendering in `hosts/zita/default.nix` to support `tailscaleMode = "redirect"` (starting with `forgejo` `:3002 -> https://git.benway.me`) and future `forwardAuth` rules, then wire `forgejo` OIDC in `modules/forgejo.nix` while preserving Git SSH (`2220`), HTTPS PAT auth, and `forgejo-runner`.

**Tech Stack:** NixOS (`nixpkgs` unstable), Authelia (`services.authelia.instances`), Caddy, Forgejo, `agenix`, `impermanence`, `alejandra`, `statix`, `nix flake check`.

**Spec:** `docs/superpowers/specs/2026-12-12-authelia-sso-design.md`

## Global Constraints

- **Immutable & declarative users:** Authelia's `authentication_backend.file.watch` must be `false`. User records are rendered into `/run/authelia-main/users.yml` (`0440 root:authelia-main`) from declarative Nix metadata and pre-hashed Argon2id `agenix` `passwordHashFile`s.
- **No IP-based auth bypasses:** Because `michael` masquerades `tailscale0 -> skylab` (`hosts/michael/routing.nix`), `zita` sees remote Tailscale subnet-routed traffic as `192.168.77.1`. Never add `192.168.77.0/24` `bypass` or `one_factor` IP shortcuts in `access_control`.
- **Single-origin OIDC / cookie scope:** Browser services migrated to Authelia must redirect `zita.<tailnet>:<tailscalePort>` to `https://${svc.domain}` (`tailscaleMode = "redirect"`). In this pilot, enable `tailscaleMode = "redirect"` on `forgejo` only; leave all other existing services untouched.
- **Modern nixpkgs Authelia schema:** Use `server.address = "tcp://127.0.0.1:${toString cfg.port}"` (not deprecated `host`/`port`), and let `secrets.oidcIssuerPrivateKeyFile` generate `identity_providers.oidc.jwks` automatically (do not define `jwks` manually in `settings`).
- **CI secret placeholder compatibility:** Guard optional `secrets/*.age` references in `hosts/zita/default.nix` with `builtins.pathExists` (matching `beszel-hub-key` / `ntfy-server-env`) and use literal `secrets/<filename>` strings so `.github/actions/setup-secrets/action.yml` discovers them cleanly.
- **Lint & evaluation gate:** All edited Nix files must pass `alejandra --check .`, `statix check .`, `nix flake check --show-trace`, and host evaluations (`agnes`, `francis`, `jerome`, `michael`, `therese`, `zita`).

## Review Focus

- **Systemd sandboxing vs. `/run/authelia-main`:** Nixpkgs `services.authelia.instances.<name>` creates the static `authelia-main` user/group and sets `StateDirectory = "authelia-main"` alongside `ProtectSystem = "strict"` and `PrivateUsers = true`. Registering `impermanence.persistentServices."authelia-main"` with `user = "authelia-main"`, `group = "authelia-main"`, and `mode = "0700"` persists state under `/persist`, while `ReadOnlyPaths = ["/run/authelia-main"]` (plus `restartTriggers = [renderScript]`) lets Authelia read rendered `users.yml` and `oidc-clients.yml` (`0440 root:authelia-main`) and ensures live `nixos-rebuild switch` updates to users or OIDC clients re-render and restart Authelia.
- **Forgejo `forgejo-admin-init` regression:** Currently `modules/forgejo.nix` runs `UPDATE user SET login_type = 0, login_source = 0` on `joel` every service start. Once `forgejo.oidc.enable = true`, `forgejo-admin-init` must preserve OIDC-linked `login_type`/`login_source` rather than resetting `joel` back to native password auth.
- **OIDC discovery boot & ACME race on `zita`:** `forgejo-oidc-init.service` queries `https://auth.benway.me/.well-known/openid-configuration` (via `michael` DNS -> `caddy` -> `authelia-main`). Order it `after = ["forgejo.service" "authelia-main.service" "caddy.service"]`, deploy `michael` before `zita` so Pi-hole resolves `auth.benway.me`, and poll/retry up to 180s (`60 * 3s`) to allow cold-start Cloudflare DNS-01 ACME issuance (`propagation_delay 15s`) before calling `forgejo admin auth add-oauth` / `update-oauth`.
- **Forgejo OIDC `--scopes` serialization:** Forgejo's `urfave/cli` `--scopes` flag is a `StringSliceFlag` — passing `"openid email profile groups"` as a single argument stores `["openid email profile groups"]` and causes `goth` to append a duplicate `openid`. Split whitespace-delimited scopes or accept a list and pass repeated `--scopes=<scope>` arguments.
- **Single OIDC secret source of truth:** Generate one plaintext secret (`secrets/forgejo-oidc.secret.age`) per client; Forgejo reads it plaintext for `add-oauth`, while `authelia-main-render.service` hashes it with `authelia crypto hash generate pbkdf2` into `/run/authelia-main/oidc-clients.yml` loaded via `settingsFiles`.

---

### Task 1: Reserve Authelia ports and extend service catalog (`data/ports.nix`, `data/services.nix`)

**Files:**
- Modify: `data/ports.nix:4-40`
- Modify: `data/services.nix:6-46`

**Interfaces:**
- Exposes `ports.authelia.internal` (`9091`), `ports.authelia.tailscale` (`9092`), and `servicesCatalog.authelia` (`auth.benway.me`), plus optional `tailscaleMode` (`"proxy"` default for untouched services, `"redirect"` for `forgejo`) and `forwardAuth` metadata for Caddy rendering.

- [ ] **Step 1: Add `authelia` ports to `data/ports.nix`**

Under `# Web & Application Services` in `data/ports.nix`, add:
```nix
    authelia = {
      internal = 9091;
      tailscale = 9092;
    };
```

- [ ] **Step 2: Add `authelia` and Forgejo `tailscaleMode` to `data/services.nix`**

In `data/services.nix`:
- Add `authelia`:
  ```nix
  authelia = {
    domain = "auth.${network.domain}";
    internalPort = ports.authelia.internal;
    tailscalePort = ports.authelia.tailscale;
  };
  ```
- On `forgejo`, add `tailscaleMode = "redirect";` (leaving all other services at implicit `"proxy"` for Phase 1+2).

- [ ] **Step 3: Verify port uniqueness and formatting**

Run:
```bash
alejandra --check data/ports.nix data/services.nix
statix check data/ports.nix data/services.nix
nix eval --json --expr '(import ./data/ports.nix).authelia'
nix eval --json --expr '(import ./data/services.nix).authelia'
```
Expected: `{"internal":9091,"tailscale":9092}` and `{"domain":"auth.benway.me","internalPort":9091,"tailscalePort":9092}` with zero collisions.

- [ ] **Step 4: Commit Task 1**

```bash
git add data/ports.nix data/services.nix
git commit -m "feat(data): reserve authelia ports and register auth.benway.me"
```

---

### Task 2: Implement `modules/authelia.nix`

**Files:**
- Create: `modules/authelia.nix`

**Interfaces:**
- Declares `options.authelia` (`enable`, `package`, `instanceName`, `domain`, `port`, `dataDir`, `secrets`, `usersFile`, `users`, `oidc`, `accessControl`, `extraSettings`).
- Configures `services.authelia.instances.${cfg.instanceName}`, `impermanence.persistentServices`, `authelia-${cfg.instanceName}-render.service`, and `firefox.publishedBookmarks.Services`.

- [ ] **Step 1: Create `modules/authelia.nix` with options and validation assertions**

Create `modules/authelia.nix` following the repo's header/module style (`# Copyright (c) Joel Benway`, `# SPDX-License-Identifier: MIT`, importing `data/ports.nix` and `data/services.nix` via `lib.custom.relativeToRoot`):
- Options:
  - `enable` (`lib.mkEnableOption "Authelia SSO and 2FA identity provider"`)
  - `package` (`lib.mkPackageOption pkgs "authelia" {}`)
  - `instanceName` (`str`, default `"main"`)
  - `domain` (`str`, default `servicesCatalog.authelia.domain`)
  - `port` (`port`, default `ports.authelia.internal`)
  - `dataDir` (`str`, default `"/var/lib/authelia-main"`)
  - `secrets`:
    - `jwtSecretFile` (`nullOr path`, default `null`)
    - `storageEncryptionKeyFile` (`nullOr path`, default `null`)
    - `sessionSecretFile` (`nullOr path`, default `null`)
    - `oidcHmacSecretFile` (`nullOr path`, default `null`)
    - `oidcIssuerPrivateKeyFile` (`nullOr path`, default `null`)
  - `usersFile` (`nullOr path`, default `null`, optional pre-rendered `users_database.yml`)
  - `users` (`attrsOf` submodule keyed by username: `displayName`, `email`, `groups` default `[]`, `passwordHashFile` `path`, `disabled` default `false`)
  - `oidc`:
    - `enable` (`bool`, default `false`)
    - `clients` (`listOf` submodule: `clientId`, `clientName`, `clientSecretFile` (`nullOr path`), `public` (`bool`, default `false`), `authorizationPolicy` (`str`, default `"two_factor"`), `requirePkce` (`bool`, default `true`), `pkceChallengeMethod` (`str`, default `"S256"`), `redirectUris` (`listOf str`), `scopes` (`listOf str`, default `["openid" "profile" "email" "groups"]`), `responseTypes` (`listOf str`, default `["code"]`), `grantTypes` (`listOf str`, default `["authorization_code"]`), `tokenEndpointAuthMethod` (`str`, default `"client_secret_basic"`), `extraConfig` (`attrsOf anything`, default `{}`))
  - `accessControl`:
    - `defaultPolicy` (`enum ["deny" "one_factor" "two_factor"]`, default `"deny"`)
    - `rules` (`listOf attrs`, default `[]`)
  - `extraSettings` (`attrsOf anything`, default `{}`)
- Assertions (when `cfg.enable`):
  - `cfg.secrets.jwtSecretFile != null`, `cfg.secrets.storageEncryptionKeyFile != null`, `cfg.secrets.sessionSecretFile != null`.
  - `(cfg.usersFile != null) || (cfg.users != {})` (must configure a declarative user source).
  - If `cfg.oidc.enable`: `cfg.secrets.oidcHmacSecretFile != null` and `cfg.secrets.oidcIssuerPrivateKeyFile != null`.

- [ ] **Step 2: Implement runtime renderer (`authelia-${instanceName}-render`) and `services.authelia.instances` wiring**

In `config = lib.mkIf cfg.enable`:
- Render `/run/authelia-${cfg.instanceName}/users.yml` (when `cfg.users != {}`) and `/run/authelia-${cfg.instanceName}/oidc-clients.yml` (when `cfg.oidc.enable && cfg.oidc.clients != []`) in a Python oneshot script (mirroring `ntfy-sh-render-env` in `modules/notify.nix`):
  - For `users.yml`: read each user's `passwordHashFile` (single line starting with `$argon2`) and write `{ users = { ... }; }` atomically with mode `0440`, owner `root`, group `"authelia-${cfg.instanceName}"`.
  - For `oidc-clients.yml`: for each client, if `clientSecretFile != null`, read the plaintext secret and invoke `${cfg.package}/bin/authelia crypto hash generate pbkdf2 --variant sha512 --iterations 310000 --password ...` (extracting the `Digest:` line) to produce `identity_providers.oidc.clients` YAML cleanly without putting plaintext secrets in `/nix/store`. Write atomically with mode `0440`, owner `root`, group `"authelia-${cfg.instanceName}"`.
- Configure `impermanence.persistentServices."authelia-${cfg.instanceName}"`:
  ```nix
  impermanence.persistentServices."authelia-${cfg.instanceName}" = {
    directory = cfg.dataDir;
    user = instanceUnit;
    group = instanceUnit;
    mode = "0700";
  };
  ```
  *(Nixpkgs `services.authelia.instances` already creates the static system user/group and sets `StateDirectory`; add `ReadWritePaths = [cfg.dataDir]` if `cfg.dataDir` is customized away from `/var/lib/${instanceUnit}`.)*
- Configure `services.authelia.instances.${cfg.instanceName}`:
  - `enable = true; inherit (cfg) package;`
  - `secrets` mapped from `cfg.secrets` (using `lib.optionalAttrs` for OIDC fields when `cfg.oidc.enable`).
  - `settingsFiles`: include rendered `/run/authelia-${cfg.instanceName}/oidc-clients.yml` when `cfg.oidc.enable && cfg.oidc.clients != []`.
  - `settings` (recursiveUpdate / merged with `cfg.extraSettings`):
    - `theme = "dark";`
    - `default_2fa_method = "webauthn";`
    - `server.address = "tcp://127.0.0.1:${toString cfg.port}";`
    - `log.level = "info";`
    - `totp.issuer = cfg.domain;`
    - `webauthn = { display_name = "Benway Homelab"; enable_passkey_login = false; };`
    - `authentication_backend.file = { path = if cfg.users != {} then "/run/authelia-${cfg.instanceName}/users.yml" else cfg.usersFile; watch = false; password.algorithm = "argon2"; };`
    - `storage.local.path = "${cfg.dataDir}/db.sqlite3";`
    - `notifier.filesystem.filename = "${cfg.dataDir}/notification.txt";`
    - `session.cookies = [{ domain = fleetNetwork.domain; authelia_url = "https://${cfg.domain}"; default_redirection_url = "https://${servicesCatalog.copyparty.domain}"; }];`
    - `access_control = { default_policy = cfg.accessControl.defaultPolicy; rules = cfg.accessControl.rules; };`
- Order `systemd.services."authelia-${cfg.instanceName}"`:
  - `after = ["authelia-${cfg.instanceName}-render.service"] ++ lib.optional (config ? age) "agenix.service";`
  - `requires = ["authelia-${cfg.instanceName}-render.service"];`
  - `restartTriggers = lib.optional needsRender renderScript;`
  - `serviceConfig.ReadOnlyPaths = ["/run/authelia-${cfg.instanceName}"];` (plus `ReadWritePaths = [cfg.dataDir]` when `cfg.dataDir != "/var/lib/${instanceUnit}"`).
- Publish bookmark under `firefox.publishedBookmarks.Services`:
  `{ name = "authelia"; tags = ["authelia" "sso" "services"]; url = "https://${cfg.domain}"; }`

- [ ] **Step 3: Verify `modules/authelia.nix` syntax, lint, and host evaluation**

Run:
```bash
alejandra --check modules/authelia.nix
statix check modules/authelia.nix
nix flake check --show-trace
```
Expected: Passes formatting, `statix`, and `nix flake check` (with `authelia.enable` still `false` by default across all hosts).

- [ ] **Step 4: Commit Task 2**

```bash
git add modules/authelia.nix
git commit -m "feat(authelia): add declarative Authelia SSO module"
```

---

### Task 3: Wire Authelia and Caddy redirect/forward-auth helpers on `zita`

**Files:**
- Modify: `hosts/zita/default.nix:16-116,241-246,349-366,443-456`

**Interfaces:**
- Activates `authelia` on `zita` when `agenix` secrets are present (guarded cleanly for CI), exposes `https://auth.benway.me`, and updates Caddy Tailscale vhost generation to support `tailscaleMode = "redirect"` and `forwardAuth`.

- [ ] **Step 1: Add guarded `age.secrets` entries in `hosts/zita/default.nix`**

Add `builtins.pathExists` checks and `age.secrets` entries (owner `"root"`, group `"authelia-main"`, mode `"0440"`—or `"0400"` `"root:root"` for `LoadCredential`/render oneshot, while keeping `oidcIssuerPrivateKeyFile` readable by `authelia-main` / systemd `LoadCredential`):
- `secrets/authelia-jwt.secret.age` -> `authelia-jwt-secret` (`mode = "0400"; owner = "authelia-main"; group = "authelia-main";`)
- `secrets/authelia-storage.key.age` -> `authelia-storage-key` (`mode = "0400"; owner = "authelia-main"; group = "authelia-main";`)
- `secrets/authelia-session.secret.age` -> `authelia-session-secret` (`mode = "0400"; owner = "authelia-main"; group = "authelia-main";`)
- `secrets/authelia-oidc-hmac.secret.age` -> `authelia-oidc-hmac` (`mode = "0400"; owner = "authelia-main"; group = "authelia-main";`)
- `secrets/authelia-oidc-issuer.key.age` -> `authelia-oidc-issuer-key` (`mode = "0400"; owner = "authelia-main"; group = "authelia-main";`)
- `secrets/joel-authelia.hash.age` -> `joel-authelia-hash` (`mode = "0400"; owner = "root"; group = "root";`)
- `secrets/forgejo-oidc.secret.age` -> `forgejo-oidc-secret` (`mode = "0440"; owner = "root"; group = "forgejo";`)

- [ ] **Step 2: Configure `authelia` block, canary, and failure alerts in `hosts/zita/default.nix`**

Add `hasAutheliaCoreSecrets` / `hasForgejoOidcSecrets` booleans and configure:
- `authelia = lib.mkIf hasAutheliaCoreSecrets { ... }`:
  - `enable = true;`
  - `secrets = { jwtSecretFile = ...; storageEncryptionKeyFile = ...; sessionSecretFile = ...; } // lib.optionalAttrs hasAutheliaOidcSecrets { oidcHmacSecretFile = ...; oidcIssuerPrivateKeyFile = ...; };`
  - `users.joel = lib.mkIf hasJoelAutheliaHash { displayName = "Joel Benway"; email = "joel@benway.me"; groups = ["admins" "users"]; passwordHashFile = config.age.secrets.joel-authelia-hash.path; };`
  - `oidc = lib.mkIf hasAutheliaOidcSecrets { enable = true; clients = lib.optionals hasForgejoOidcSecret [ { clientId = "forgejo"; clientName = "Forgejo"; clientSecretFile = config.age.secrets.forgejo-oidc-secret.path; authorizationPolicy = "two_factor"; redirectUris = ["https://${servicesCatalog.forgejo.domain}/user/oauth2/authelia/callback"]; } ]; };`
  - `accessControl = { defaultPolicy = "deny"; rules = [ { domain = [servicesCatalog.authelia.domain]; policy = "bypass"; } { domain = [servicesCatalog.forgejo.domain]; policy = "two_factor"; } ]; };` *(Note: `auth.benway.me` itself must allow reaching the portal; Authelia ignores/permits its own login routes, or set `{ domain = [servicesCatalog.forgejo.domain]; subject = "group:admins"; policy = "two_factor"; }`—verify `authelia` rule semantics in Phase 1 live check).*
- Append `lib.optional hasAutheliaCoreSecrets "authelia-main"` to `notify.client.onFailureUnits` and `auto-update.canary.services`.

- [ ] **Step 3: Update `renderCaddyBody` and Tailscale vhost generation in `hosts/zita/default.nix`**

Update `hosts/zita/default.nix`:
- Keep `${svc.domain}` using `import cf_tls` and `renderCaddyBody svc` (extended to emit `forward_auth` blocks when `(svc.forwardAuth.enable or false)` is true).
- Update `${hostname}.${config.tailscale.tailnet}:${toString svc.tailscalePort}` so when `(svc.tailscaleMode or "proxy") == "redirect"`, it emits:
  ```caddy
  redir https://${svc.domain}{uri} 302
  ```
  and otherwise keeps `renderCaddyBody svc`.
  *(Wait: because `authelia` itself does not set `tailscaleMode = "redirect"` or sets `"redirect"`, decide cleanly: setting `tailscaleMode = "redirect"` on `authelia` too redirects `zita.<tailnet>:9092 -> https://auth.benway.me` once Split DNS is live!)*

- [ ] **Step 4: Verify `zita` evaluation and Caddy build**

Run:
```bash
alejandra --check hosts/zita/default.nix
statix check hosts/zita/default.nix
nix flake check --show-trace
nix eval ".#nixosConfigurations.zita.config.system.build.toplevel.drvPath"
```
Expected: All evaluations pass cleanly even when dummy placeholders are absent/present.

- [ ] **Step 5: Commit Task 3**

```bash
git add hosts/zita/default.nix
git commit -m "feat(zita): wire authelia instance and Caddy tailscale redirect support"
```

---

### Task 4: Integrate Forgejo OIDC Pilot (`modules/forgejo.nix` + `hosts/zita/default.nix`)

**Files:**
- Modify: `modules/forgejo.nix:16-93,133-150,174-233`
- Modify: `hosts/zita/default.nix:218-221`

**Interfaces:**
- Adds `forgejo.oidc` option block (`enable`, `providerName`, `clientId`, `clientSecretFile`, `autoDiscoverUrl`, `scopes`, `autoRegister`, `skipLocal2fa`), preserves OIDC-linked users in `forgejo-admin-init`, and provisions the `authelia` OAuth source idempotently via `forgejo-oidc-init.service`.

- [ ] **Step 1: Add `options.forgejo.oidc` to `modules/forgejo.nix`**

Add under `options.forgejo`:
- `oidc.enable` (`bool`, default `false`)
- `oidc.providerName` (`str`, default `"authelia"`)
- `oidc.clientId` (`str`, default `"forgejo"`)
- `oidc.clientSecretFile` (`nullOr path`, default `null`)
- `oidc.autoDiscoverUrl` (`str`, default `"https://${servicesCatalog.authelia.domain}/.well-known/openid-configuration"`)
- `oidc.scopes` (`coercedTo str` / `listOf str`, default `["openid" "email" "profile" "groups"]`)
- `oidc.autoRegister` (`bool`, default `true`)
- `oidc.skipLocal2fa` (`bool`, default `true`)

Add assertion when `cfg.oidc.enable`: `cfg.oidc.clientSecretFile != null`.

- [ ] **Step 2: Configure `oauth2_client` settings and fix `forgejo-admin-init` in `modules/forgejo.nix`**

- In `services.forgejo.settings`:
  - Keep `service.DISABLE_REGISTRATION = true;` (disables local password signups).
  - Under `lib.mkIf cfg.oidc.enable`, add:
    ```nix
    oauth2_client = {
      ENABLE_AUTO_REGISTRATION = cfg.oidc.autoRegister;
      ACCOUNT_LINKING = "auto";
      USERNAME = "preferred_username";
      UPDATE_AVATAR = false;
    };
    ```
- In `systemd.services.forgejo-admin-init`:
  - Guard the `UPDATE user SET login_type = 0, login_source = 0` reset with `lib.optionalString (!cfg.oidc.enable)` (or only run it when `login_source = 0`), so once `joel` links/signs in via Authelia (`login_type = 6`), service restarts do **not** strip the OIDC link.

- [ ] **Step 3: Add `systemd.services.forgejo-oidc-init` in `modules/forgejo.nix`**

Create `systemd.services.forgejo-oidc-init = lib.mkIf cfg.oidc.enable`:
- `wantedBy = ["multi-user.target"];`
- `after = ["forgejo.service" "forgejo-admin-init.service" "authelia-main.service" "caddy.service"] ++ lib.optional (config ? age) "agenix.service";`
- `wants = ["forgejo.service" "authelia-main.service" "caddy.service"];`
- Script logic:
  1. Wait up to 60 attempts (3s each, 180s total) for `${cfg.oidc.autoDiscoverUrl}` to return HTTP 200 via `curl -fsS` (accommodates cold-start Cloudflare DNS-01 ACME issuance for `auth.benway.me`).
  2. Read `SECRET="$(tr -d '\r\n' < '${cfg.oidc.clientSecretFile}')"`.
  3. Query `runuser -u forgejo -- sqlite3 '${cfg.dataDir}/data/forgejo.db' "SELECT id FROM login_source WHERE name = '${cfg.oidc.providerName}' LIMIT 1;"`.
  4. If empty, run `forgejo admin auth add-oauth --provider=openidConnect --name="${cfg.oidc.providerName}" --key="${cfg.oidc.clientId}" --secret="$SECRET" --auto-discover-url="${cfg.oidc.autoDiscoverUrl}"` with `--skip-local-2fa` (when `skipLocal2fa = true`) and repeated `--scopes=<scope>` flags (so Forgejo trusts Authelia's 2FA without re-prompting for Forgejo-local 2FA and stores a JSON array of individual scopes rather than a single space-joined string).
  5. If present, run `forgejo admin auth update-oauth --id="$AUTH_ID" ...` so client secret, discovery URL, `--skip-local-2fa`, or scope updates apply declaratively.

- [ ] **Step 4: Enable `forgejo.oidc` in `hosts/zita/default.nix`**

Update `forgejo` in `hosts/zita/default.nix`:
```nix
  forgejo = {
    enable = true;
    admin.passwordFile = config.age.secrets.joel-passphrase.path;
    oidc = lib.mkIf (hasAutheliaCoreSecrets && hasAutheliaOidcSecrets && hasForgejoOidcSecret) {
      enable = true;
      clientSecretFile = config.age.secrets.forgejo-oidc-secret.path;
    };
  };
```

- [ ] **Step 5: Run full repo lint, flake check, and host closure evaluations**

Run:
```bash
nix run nixpkgs#alejandra -- --check .
nix run nixpkgs#statix -- check .
nix flake check --show-trace
for h in agnes francis jerome michael zita; do
  nix eval ".#nixosConfigurations.${h}.config.system.build.toplevel.drvPath"
done
nix eval ".#nixosConfigurations.therese.config.system.build.isoImage.drvPath"
```
Expected: All formatting, lint, flake, and host evaluations pass with exit code 0.

- [ ] **Step 6: Commit Task 4**

```bash
git add modules/forgejo.nix hosts/zita/default.nix
git commit -m "feat(forgejo): integrate Authelia OIDC pilot"
```

---

## Post-Deployment & Live Verification Checklist (Phase 1 -> Phase 2)

1. **Generate and commit `agenix` secrets** (encrypted for `zita` and `admins` in `secrets/`, updating `secrets/agenix-rules.nix`, pushing the `nixos-secrets` submodule, and updating the submodule commit pointer in `nixcfg` before merging to `master`):
   - Random high-entropy strings (`openssl rand -hex 32`): `authelia-jwt.secret.age`, `authelia-storage.key.age`, `authelia-session.secret.age`, `authelia-oidc-hmac.secret.age`, `forgejo-oidc.secret.age`.
   - RSA-4096 PEM private key (`openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:4096`): `authelia-oidc-issuer.key.age`.
   - Argon2id hash (`nix run nixpkgs#authelia -- crypto hash generate argon2 --variant argon2id`): `joel-authelia.hash.age`. Store **only** the `$argon2id$...` digest value (strip any `Digest: ` prefix or prompts; `authelia-main-render` rejects files not starting with `$argon2`).
2. **Deploy `michael` first (DNS prerequisite):** Rebuild and switch `michael` so Pi-hole/dnsmasq publishes `cname=auth.benway.me,zita.skylab.home` from `data/services.nix` before `zita` runs `forgejo-oidc-init`.
3. **Configure Tailscale Split DNS:** In Tailscale Admin Console (`https://login.tailscale.com/admin/dns`), add Split DNS for `benway.me` pointing to `192.168.77.1` (`michael`).
4. **Deploy `zita` and run Phase 1 verification:**
   - `systemctl status authelia-main authelia-main-render` is active.
   - `https://auth.benway.me` loads over `skylab` and remotely over Tailscale; `joel` logs in and enrolls a WebAuthn passkey/security key in hardened Firefox on `francis` plus a TOTP backup in Vaultwarden.
5. **Phase 2 verification (`forgejo` pilot):**
   - `systemctl status forgejo-oidc-init` succeeded; `https://zita.gentoo-humboldt.ts.net:3002` returns HTTP 302 to `https://git.benway.me`.
   - `https://git.benway.me` "Sign in with authelia" completes 2FA SSO and logs into `joel`.
   - `git clone` / `git push` over SSH (`ssh://git@git.benway.me:2220/...`), HTTPS PAT git operations, and a `forgejo-runner` CI workflow continue working without interruption.
   - Untouched services (`actual`, `beszel`, `vaultwarden`, `copyparty`, `jellyfin`, `ntfy`) behave identically to pre-rollout.
