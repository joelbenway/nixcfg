# Design: Authelia SSO & Self-Hosted Service Integration

**Date:** 2026-12-12
**Status:** Proposed

## Intent & Why

Self-hosted services on `zita` (`forgejo`, `actual`, `beszel`, `vaultwarden`, `copyparty`, `jellyfin`, `ntfy`) currently manage authentication independently—each with its own user store, password policy, and session lifecycle. Adding an Authelia module built on nixpkgs `services.authelia.instances.<name>` establishes a single declarative Identity Provider (IdP) supporting OpenID Connect (OIDC), Caddy `forward_auth`, and hardware/passkey 2FA across the homelab without weakening machine-to-machine or non-browser client workflows.

## Goals, Non-Goals & Anti-Goals

- **Goals:**
  - Introduce a reusable `modules/authelia.nix` wrapping `services.authelia.instances.<name>` with `nixcfg` conventions (`data/ports.nix`, `data/services.nix`, `impermanence.persistentServices`, `agenix`, `firefox.publishedBookmarks`, `notify`, `auto-update` canary).
  - Standardize browser access on `https://*.benway.me` (via Tailscale Split DNS to `michael`) and redirect browser-oriented `zita.<tailnet>:<tailscalePort>` listeners to `https://${svc.domain}` so OIDC `redirect_uris` and session cookies share a single canonical origin.
  - Integrate each self-hosted service using the mechanism that preserves its native/CLI clients (OIDC for Forgejo, Actual Budget, Beszel Hub, Vaultwarden, and Jellyfin; Caddy `forward_auth` + IdP headers for Copyparty and Vaultwarden `/admin*`; native bearer-token auth retained for `ntfy` and `harmonia`).
  - Enforce `two_factor` authentication (WebAuthn/Passkeys primary + TOTP backup) on sensitive/admin services using pre-hashed Argon2id credentials stored via `agenix`.
- **Non-Goals:**
  - Exposing `zita` services directly to the public internet (WAN `80`/`443` remain closed on `michael`).
  - Deploying an LDAP directory (`lldap`); Authelia's immutable file backend is sufficient for the family user set (`joel`, `katy`, and optionally `eliza`).
  - Replacing local decryption master passwords in zero-knowledge apps (Vaultwarden vault decryption, Actual E2E budget encryption).
  - Putting `harmonia` (`binary-cache`) or `ntfy` API/SSE endpoints behind interactive browser auth.
- **Anti-Goals:**
  - Relying on source-IP `bypass` or `one_factor` shortcuts for `192.168.77.0/24` (`skylab`)—because `michael` masquerades `tailscale0 -> skylab` traffic (`hosts/michael/routing.nix`), remote Tailscale peers hitting `zita` over the subnet route appear as `192.168.77.1`.
  - Leaving unprotected `zita.<tailnet>:<tailscalePort>` endpoints live alongside `forward_auth`-protected `*.benway.me` domains.
  - Hashing plaintext passphrases like `joel-passphrase` at boot for Authelia's Argon2id user store.

## Constraints & Current State

- **Central service & port catalogs ([data/ports.nix](../../data/ports.nix), [data/services.nix](../../data/services.nix), [data/network.nix](../../data/network.nix)):**
  - `data/ports.nix` enforces port uniqueness at eval time. Ports `9091` and `9092` are unassigned.
  - `hosts/michael/dns.nix` emits `cname=${svc.domain},zita.skylab.home` for every entry in `data/services.nix`.
  - `hosts/zita/default.nix` opens `svc.tailscalePort` in the firewall and generates two Caddy vhosts per entry in `data/services.nix`: `${svc.domain}` (`import cf_tls`) and `${hostname}.${config.tailscale.tailnet}:${toString svc.tailscalePort}`.
- **Network & Tailscale ([hosts/michael/routing.nix](../../hosts/michael/routing.nix), [hosts/common/workstation.nix](../../hosts/common/workstation.nix)):**
  - Workstations enable `tailscale.acceptDns = true` and `tailscale.acceptRoutes = true`.
  - `michael` advertises `192.168.77.0/24` and masquerades `iifname "tailscale0" oifname != "tailscale0"`.
- **Impermanence & Storage ([modules/impermanence.nix](../../modules/impermanence.nix), [hosts/zita/storage.nix](../../hosts/zita/storage.nix)):**
  - Services using `DynamicUser = true` with `/var/lib/private/...` require activation workarounds (like `fixVarLibPrivate` for `actual` in `hosts/zita/default.nix`). Using `impermanence.persistentServices.<name>` with `createUser = true` avoids this and orders the systemd unit after the `/persist` mount.
  - `/mnt/cache/appdata` resides on the Btrfs RAID-1 SSD pool and is exempt from `mergerfs-mover` HDD eviction.
- **Secrets & CI ([.github/actions/setup-secrets/action.yml](../../.github/actions/setup-secrets/action.yml)):**
  - CI scans `hosts/`, `modules/`, `users/`, and `data/` for `secrets/<name>` references to synthesize dummy placeholder files when the private `secrets` submodule is absent; optional secrets on `zita` use `builtins.pathExists` guards.
- **Workstation Browser & Security Hardware ([hosts/configuration.nix](../../hosts/configuration.nix), [modules/firefox.nix](../../modules/firefox.nix)):**
  - `services.pcscd.enable = true` is enabled fleet-wide.
  - Firefox force-installs the Bitwarden extension, sets `privacy.fingerprintingProtection = true` (retaining WebAuthn support, unlike strict `resistFingerprinting`), and clears cookies on shutdown (`privacy.clearOnShutdown.cookies = true`).

## Decided Architecture

### 1. Port & Service Catalog (`data/ports.nix`, `data/services.nix`)

1. Reserve ports in `data/ports.nix`:
   ```nix
   authelia = {
     internal = 9091;
     tailscale = 9092;
   };
   ```
2. Add `authelia` to `data/services.nix` with `domain = "auth.${network.domain}"` (`auth.benway.me`).
3. Extend the `data/services.nix` record schema with optional reverse-proxy policy fields consumed by `renderCaddyBody` in `hosts/zita/default.nix`:
   - `forwardAuth`: `{ enable ? false; paths ? ["*"]; copyHeaders ? ["Remote-User" "Remote-Groups" "Remote-Email" "Remote-Name"]; extraHeaders ? {}; }` — when enabled, Caddy inserts `forward_auth 127.0.0.1:${toString ports.authelia.internal}` using `uri /api/authz/forward-auth` (for either the whole vhost or specific `path` matchers such as `/admin*`).
   - `tailscaleMode`: `"redirect"` (default for browser services once Split DNS is active) or `"proxy"` (retained for API/machine endpoints like `ntfy` on `:2587`). When `"redirect"`, `zita.<tailnet>:<tailscalePort>` serves `redir https://${svc.domain}{uri} 302` instead of exposing a duplicate un-cookie-scoped origin.

### 2. Tailscale Split DNS & Single-Origin Cookie Scope

- Configure Tailscale Split DNS in the Tailscale Admin Console so `benway.me` queries resolve against `192.168.77.1` (`michael`'s Pi-hole, reachable via `192.168.77.0/24` subnet routing).
- Set Authelia `session.cookies` to a single cookie domain:
  ```nix
  session.cookies = [
    {
      domain = "benway.me";
      authelia_url = "https://auth.benway.me";
      default_redirection_url = "https://files.benway.me";
    }
  ];
  ```
- Keep `zita.<tailnet>:2587` (`ntfy`) and `zita.<tailnet>:8081` (`llm`) proxying directly for CLI/agent/mobile clients.

### 3. `modules/authelia.nix` Design

Wrap nixpkgs `services.authelia.instances.<instanceName>` behind `options.authelia`:

- **Core options (`options.authelia`):**
  - `enable`: `lib.mkEnableOption "Authelia SSO and 2FA identity provider"`.
  - `package`: `lib.mkPackageOption pkgs "authelia" {}`.
  - `instanceName`: `str`, default `"main"`.
  - `domain`: `str`, default `servicesCatalog.authelia.domain`.
  - `port`: `port`, default `ports.authelia.internal`.
  - `dataDir`: `str`, default `"/var/lib/authelia-main"` (persisted via `impermanence.persistentServices` with static `authelia-main` user/group ownership; add `ReadWritePaths` if overridden away from `/var/lib/${instanceUnit}`).
  - `secrets`: submodule with `jwtSecretFile`, `storageEncryptionKeyFile`, `sessionSecretFile`, and optional `oidcHmacSecretFile`, `oidcIssuerPrivateKeyFile`—wired directly to `services.authelia.instances.${cfg.instanceName}.secrets` (systemd `LoadCredential`).
  - `usersFile` (`nullOr path`) or declarative `users` list (`username`, `displayName`, `email`, `groups`, `passwordHashFile`):
    - Each user stores a pre-hashed Argon2id digest in `agenix` (`passwordHashFile`) or a single encrypted `authelia-users.yml.age` (`usersFile`).
    - When using declarative `users`, a `preStart` / generator service writes `/run/authelia-${cfg.instanceName}/users.yml` (`0400 authelia-main:authelia-main`) before `authelia-main` starts.
    - Configure `authentication_backend.file.watch = false` so Authelia treats the file store as declarative and immutable.
  - `oidc`: `{ enable = false; clients = []; }` populating `identity_providers.oidc.clients` (with `cors` / `jwks` / `authorization_policies` defaults).
  - `accessControl`: `{ defaultPolicy = "deny"; rules = []; }` populating `access_control`.
  - `extraSettings`: `attrsOf anything` deep-merged into `services.authelia.instances.${cfg.instanceName}.settings`.
- **2FA, Session, & Notifier Defaults:**
  - `default_2fa_method = "webauthn"`; enable both WebAuthn (hardware keys over `pcscd`/CTAP2 and Bitwarden passkeys) and TOTP (fallback stored in Vaultwarden). Keep username + password + 2FA (`enable_passkey_login = false` initially).
  - `storage.local.path = "${cfg.dataDir}/db.sqlite3"`.
  - `notifier.filesystem.filename = "${cfg.dataDir}/notification.txt"` (since local file-backend users are declarative and password resets are managed via `agenix`, no external SMTP relay is required).
- **Host Wiring (`hosts/zita/default.nix`):**
  - Guard new `age.secrets` entries (`authelia-jwt-secret`, `authelia-storage-key`, `authelia-session-secret`, `authelia-oidc-hmac`, `authelia-oidc-issuer-key`, `authelia-users`) with `builtins.pathExists` so CI evaluation succeeds before secrets are provisioned.
  - Add `"authelia-main"` to `notify.client.onFailureUnits` and `auto-update.canary.services`.
  - Publish `"https://${cfg.domain}"` under `firefox.publishedBookmarks.Services`.

### 4. Access Control Policy Baseline

Enforce `default_policy = "deny"` with domain-based rules (no IP-based exemptions for `192.168.77.0/24`):

- **`two_factor`:** `auth.benway.me`, `vault.benway.me`, `git.benway.me`, `budget.benway.me`, `metrics.benway.me`, and any proxied admin UIs (`dns.benway.me`, `net.benway.me`).
- **`one_factor` (or `two_factor`):** `files.benway.me` (`copyparty`) and `jellyfin.benway.me` (OIDC).

---

## Self-Hosted Service Integration Spec

### Integration Matrix

| Service | Domain (`*.benway.me`) | Ports (`int`/`ts`) | Auth Mechanism | Tailscale Port Mode | Critical Integration Constraint |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Forgejo** | `git.benway.me` | `3001` / `3002` | Native OIDC | `redirect` | Update `forgejo-admin-init` not to reset `login_type=0`; never global `forward_auth` |
| **Actual Budget** | `budget.benway.me` | `5005` / `5006` | Native OIDC | `redirect` | Replace `actual.nix` SQLite `password`-forcing `preStart` hook |
| **Beszel Hub** | `metrics.benway.me` | `8090` / `8091` | Native OIDC (PocketBase) | `redirect` | Keep password auth enabled so `beszel-query` / Hermes API login still works |
| **Vaultwarden** | `vault.benway.me` | `8222` / `8223` | Native OIDC + `forward_auth` (`/admin*`) | `redirect` | Never `forward_auth` on `/` (breaks Bitwarden extensions/apps) |
| **Copyparty** | `files.benway.me` | `3920` / `3923` | Caddy `forward_auth` + IdP headers | `redirect` | Use `idp-h-key` shared secret; handle WebDAV/non-browser clients explicitly |
| **Jellyfin** | `jellyfin.benway.me` | `8096` / `8097` | OIDC (`jellyfin-plugin-sso`) | `redirect` | Never global `forward_auth` (breaks TV/mobile apps); use Quick Connect on TVs |
| **ntfy** | `notify.benway.me` | `2586` / `2587` | Native bearer tokens | `proxy` | Do not put behind Authelia (breaks `fleet-notify`, SSE desktop, Android app) |
| **llama-server** | Optional `llm.benway.me` | `8080` / `8081` | Optional `forward_auth` on domain | `proxy` | Keep `127.0.0.1:8080` (Hermes) and `tailscale0:8081` (OpenCode) unproxied |
| **ntopng / Pi-hole** | Optional `net.` / `dns.` | `3000` / `80` (`michael`) | Optional `forward_auth` (`two_factor`) | N/A | Only if proxied via `zita` Caddy; otherwise stays LAN/Tailscale-restricted on `michael` |
| **Harmonia** | Unlisted | `5000` | Nix Ed25519 signing | N/A | Machine-to-machine Nix substituter; do not put behind Authelia |

### Per-Service Specification

1. **Forgejo ([modules/forgejo.nix](../../modules/forgejo.nix))**
   - **Authelia OIDC Client:** `client_id = "forgejo"`, `authorization_policy = "two_factor"`, `consent_mode = "implicit"`, `require_pkce = true`, `pkce_challenge_method = "S256"`, `redirect_uris = ["https://git.benway.me/user/oauth2/authelia/callback"]`, `scopes = ["openid" "email" "profile" "groups"]`.
   - **Module updates:**
     - Add an idempotent OIDC auth-source provisioning step reading the plaintext client secret from `agenix` and running `forgejo admin auth add-oauth --provider=openidConnect --name=authelia ... --auto-discover-url=https://auth.benway.me/.well-known/openid-configuration --skip-local-2fa`.
     - Guard or remove the `UPDATE user SET login_type = 0, login_source = 0` statement in `forgejo-admin-init` ([modules/forgejo.nix](../../modules/forgejo.nix#L213-L215)) once `joel` is linked to Authelia so restarts do not revert `joel` back to local password auth.
     - Keep `forgejo-runner` targeting `http://127.0.0.1:3001` and Git SSH on port `2220`.

2. **Actual Budget ([modules/actual.nix](../../modules/actual.nix))**
   - **Authelia OIDC Client:** `client_id = "actual"`, `authorization_policy = "two_factor"`, `redirect_uris = ["https://budget.benway.me/openid/callback"]`, `scopes = ["openid" "profile" "groups" "email"]`.
   - **Module updates:**
     - Configure Actual's `openId` settings (`discoveryURL = "https://auth.benway.me"`, `client_id = "actual"`, `client_secret` via an `agenix` `EnvironmentFile` `ACTUAL_OPENID_CLIENT_SECRET`, `server_hostname = "https://budget.benway.me"`, `authMethod = "oauth2"`).
     - Update the `preStart` SQLite hook ([modules/actual.nix](../../modules/actual.nix#L57-L74)) to allow/activate `openid` in `account.sqlite` instead of forcing `password`-only.
     - Retain `header Cross-Origin-Resource-Policy cross-origin` in `data/services.nix`.
     - **First login:** The first OIDC user to sign in claims Actual server ownership.

3. **Beszel Hub ([modules/beszel.nix](../../modules/beszel.nix))**
   - **Authelia OIDC Client:** `client_id = "beszel"`, `authorization_policy = "two_factor"`, `require_pkce = true`, `pkce_challenge_method = "S256"`, `redirect_uris = ["https://metrics.benway.me/api/oauth2-redirect"]`, `scopes = ["openid" "email" "profile"]`.
   - **Module & Hub updates:**
     - Set `USER_CREATION = "true"` and `OAUTH_DEFAULT_USER_ROLE = "user"` in `services.beszel.hub.environment`, and configure the OpenID Connect provider in PocketBase (`/_/#/settings` -> `users` collection -> OAuth2) pointing to `https://auth.benway.me/api/oidc/{authorization,token,userinfo}`.
     - **Preserve `DISABLE_PASSWORD_AUTH = false` (default):** [pkgs/beszel-query/beszel_query.py](../../pkgs/beszel-query/beszel_query.py#L87-L94) authenticates Hermes against `http://127.0.0.1:8090` using `BESZEL_API_EMAIL` / `BESZEL_API_PASSWORD` from `beszel-hermes.env`.

4. **Vaultwarden ([modules/vaultwarden.nix](../../modules/vaultwarden.nix))**
   - **Hybrid Integration:**
     - **Gateway (`/admin*`):** Protect `/admin*` in Caddy with `forward_auth` (`authorization_policy = "two_factor"`) so the admin panel is unreachable without an Authelia 2FA session even if `ADMIN_TOKEN` is exposed.
     - **Application (`/`):** Enable Vaultwarden's native OIDC (`SSO_ENABLED = true`, `SSO_ONLY = false`, `SSO_AUTHORITY = "https://auth.benway.me"`, `SSO_CLIENT_ID = "vaultwarden"`, `SSO_CLIENT_SECRET` in `vaultwarden-env`, `SSO_SCOPES = "profile email offline_access"`, `SSO_PKCE = true`; `redirect_uris = ["https://vault.benway.me/identity/connect/oidc-signin"]`).
   - **Why hybrid:** The force-installed Bitwarden Firefox extension ([modules/firefox.nix](../../modules/firefox.nix#L174-L178)), mobile apps, and WebSockets (`/notifications/hub`) break if `/` is gated by `forward_auth`. Vaultwarden OIDC handles login; the user's master password still decrypts the vault locally.

5. **Copyparty ([modules/copyparty.nix](../../modules/copyparty.nix))**
   - **Forward Auth + IdP Headers:**
     - Caddy applies `forward_auth 127.0.0.1:9091` (`copy_headers Remote-User Remote-Groups Remote-Email Remote-Name`) and injects an `X-Idp-Key` header inside `reverse_proxy 127.0.0.1:3920 { header_up X-Idp-Key {env.COPYPARTY_IDP_KEY} }` (extending `renderCaddyBody` in `hosts/zita/default.nix` for `reverse_proxy` subdirectives and using `systemd.services.caddy.serviceConfig.EnvironmentFile` list or a merged env file since nixpkgs `services.caddy.environmentFile` accepts a single path).
     - Inside `containers.copyparty` (which already binds `127.0.0.1:3920` with `rproxy = 1` and `xff-src = "127.0.0.1,::1"`), set `idp-h-usr = "remote-user"`, `idp-h-grp = "remote-groups"`, and `idp-h-key` (bind-mounted read-only from `agenix`, matching the existing `passwordBindMounts` pattern) so localhost processes cannot spoof `Remote-User`.
     - Populate `copyparty.users` and map volume ACLs in `modules/copyparty.nix` to Authelia usernames/groups (`/${u}`, `/public`, `/media` write access for `mediaWriters`).
     - If WebDAV/`rclone` access is needed later, add a dedicated Authelia `bypass` rule or separate WebDAV path using Copyparty's native credentials.

6. **Jellyfin ([modules/jellyfin.nix](../../modules/jellyfin.nix))**
   - **Native OIDC via `jellyfin-plugin-sso`:**
     - Configure Authelia OIDC client `jellyfin` (`redirect_uris = ["https://jellyfin.benway.me/sso/OID/redirect/authelia"]`, `token_endpoint_auth_method = "client_secret_post"`, `authorization_policy = "one_factor"`).
     - Install `SSO-Auth` (`jellyfin-plugin-sso`) in Jellyfin for web browser SSO (rendering `SSO-Auth.xml` with the OIDC client secret at runtime via `agenix`, never in `/nix/store`), while keeping native Jellyfin accounts / Quick Connect active for TV, mobile, and casting clients (which break under Caddy `forward_auth`).
     - Access scope: all configured Authelia identities are household users (`joel`, optionally `katy`), so the `jellyfin` client intentionally omits a service-specific group restriction and grants access to all libraries (`EnableAllFolders = true`, `EnableFolderRoles = false`), with `admins` mapped to Jellyfin admin permissions. Revisit `Roles` / folder role mappings before adding non-household Authelia accounts.

7. **ntfy ([modules/notify.nix](../../modules/notify.nix))**
   - **No Authelia integration:** Retain `auth-default-access = "deny-all"` and least-privilege bearer tokens (`fleet-pub`, `fleet-sub`, `joel`). Both `https://notify.benway.me` and `https://zita.<tailnet>:2587` must remain exempt from `forward_auth` so `fleet-notify`, `fleet-notify-desktop`, Beszel webhooks, and the Android `ntfy` app remain operational.

8. **Infrastructure & Non-Catalog Services**
   - **`llm` ([modules/llm.nix](../../modules/llm.nix)):** Keep `127.0.0.1:8080` and `tailscale0:8081` untouched for Hermes and OpenCode. If a browser UI domain (`llm.benway.me`) is added to `data/services.nix` later, gate it with Caddy `forward_auth`.
   - **`telemetry` ([modules/telemetry.nix](../../modules/telemetry.nix)) & `pihole-web` ([hosts/michael/dns.nix](../../hosts/michael/dns.nix)):** Remain internal on `michael`; if exposed on `benway.me` via `zita`'s Caddy in the future, require `forward_auth` with `two_factor`.
   - **`binary-cache` ([modules/binary-cache.nix](../../modules/binary-cache.nix)):** Remains unproxied on `zita:5000`.

## Rollout & Verification Plan

### Phase 1: Core Authelia & Split DNS
1. Generate `agenix` secrets in `secrets/` (`authelia-jwt-secret.age`, `authelia-storage-key.age`, `authelia-session-secret.age`, `authelia-oidc-hmac.age`, `authelia-oidc-issuer-key.age`, and `joel-authelia.hash.age` containing only the `$argon2id$...` digest), update `secrets/agenix-rules.nix`, push `nixos-secrets`, and update the submodule pointer in `nixcfg`.
2. Add `authelia` to `data/ports.nix` (`9091`/`9092`) and `data/services.nix` (`auth.benway.me`), implement `modules/authelia.nix`, and wire `hosts/zita/default.nix` (adding optional `forwardAuth` / `tailscaleMode` support to `renderCaddyBody`, defaulted off/unchanged for existing services).
3. Deploy `michael` first so Pi-hole/dnsmasq publishes `cname=auth.benway.me,zita.skylab.home`, add Tailscale Split DNS (`benway.me -> 192.168.77.1`) in Tailscale Admin Console, and verify `nix flake check` + host builds (`zita`, `michael`, workstations).
4. Deploy `zita` and verify `https://auth.benway.me` login, WebAuthn key/passkey enrollment in hardened Firefox on `francis`, and TOTP backup enrollment—with no existing services altered yet.

### Phase 2: Forgejo Testbed (Pilot Service)
Use `forgejo` (`git.benway.me`) as the sole pilot service to validate OIDC, `two_factor` policy, and single-origin Tailscale redirects end-to-end before touching any other service:
1. Enable `tailscaleMode = "redirect"` on `forgejo` (`zita.<tailnet>:3002 -> https://git.benway.me`) and confirm reachability both on `skylab` and remotely over Tailscale.
2. Register the `forgejo` OIDC client in Authelia (`two_factor`), add the Forgejo `agenix` OIDC secret, update `forgejo-admin-init` in `modules/forgejo.nix` so it does not clobber OIDC-linked accounts, and provision the `authelia` OAuth source.
3. Verify:
   - Browser SSO login at `https://git.benway.me` with WebAuthn and TOTP 2FA.
   - HTTPS `git` operations with personal access tokens, Git SSH on port `2220`, and `forgejo-runner` CI jobs remain unaffected.
   - Clean recovery path (local password fallback if OIDC is temporarily toggled off) before proceeding to Phase 3.

### Phase 3: Remaining Services Rollout
Roll out the remaining services incrementally once the Forgejo testbed has soaked cleanly:
1. **Caddy `forward_auth` & Tailscale redirects:** Update `renderCaddyBody` in `hosts/zita/default.nix` to support `reverse_proxy` subdirectives (`header_up`) and a Caddy `EnvironmentFile` list, enable `tailscaleMode = "redirect"` for the remaining browser services in `data/services.nix`, and enable `forward_auth` on `vault.benway.me/admin*` (verifying Bitwarden Firefox extension sync still works while `/admin` requires 2FA) and `files.benway.me` (verifying `Remote-User` login and `idp-h-key` spoofing protection against direct `curl -H "Remote-User: joel" http://127.0.0.1:3920`).
2. **Actual Budget:** Update `modules/actual.nix` `preStart` + `openId` config, verify how existing `password`-initialized `account.sqlite` transitions to `openid` without orphaning budget ownership, complete OIDC login as `joel`, and verify budget decryption and `Cross-Origin-Resource-Policy`.
3. **Beszel Hub:** Configure PocketBase OIDC provider with `USER_CREATION=true`, verify browser SSO on `metrics.benway.me`, and verify `beszel-query` / Hermes continues authenticating with `beszel-hermes.env`.
4. **Vaultwarden & Jellyfin:** Verify `SSO_*` support in the pinned `pkgs.vaultwarden` version and enable `SSO_ENABLED=true` atomically with `tailscaleMode = "redirect"` on Vaultwarden (verify OIDC + master password unlock), and enable `jellyfin-plugin-sso` on Jellyfin with runtime-rendered `SSO-Auth.xml` (verify web SSO + native mobile/TV client playback).
