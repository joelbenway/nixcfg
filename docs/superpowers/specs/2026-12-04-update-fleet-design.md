# Design: On-Demand Fleet Update Orchestrator (`scripts/update_fleet`)

**Date:** 2026-12-04
**Status:** Approved

## Intent & Problem

`.github/workflows/flake-update.yml` updates `flake.lock` once per week (Monday 04:00 UTC) and only verifies `nix flake check` plus `nix eval` across the 6 hosts. When an upstream bump introduces a runtime build failure (for example, `hex-3.5.2.drv` test failure on desktop hosts or a `caddy` plugin hash mismatch on `zita`), the repo gets stuck with a broken bump or must wait up to 7 days for the next Monday cron to retry, and hosts wait up to 24 hours for their daily `nixos-auto-update.timer` after `master` updates.

`scripts/update_fleet` gives the operator a single local command to retry a full or targeted `flake.lock` update anytime outside GitHub Actions, verify real NixOS host builds *before* pushing `flake.lock` to `master`, and immediately roll the verified update out across reachable fleet hosts.

## Goals & Non-Goals

- **Goals:**
  - Trigger full (`nix flake update`) or single-input (`--input <name>`) `flake.lock` updates locally on demand.
  - Validate `nix flake check` and build real host closures (`zita`, `michael`, `francis`, `agnes`, `jerome` `.toplevel`, plus `therese` `.isoImage.drvPath` evaluation) *before* committing/pushing `flake.lock` to `master`.
  - Restore `flake.lock` cleanly on build/check failure (unless `--keep-lock` is passed).
  - Push verified `flake.lock` commits to `origin/master` (or open a PR via `--pr`).
  - Trigger `nixos-auto-update.service` across reachable fleet hosts in dependency order (`zita` first so Harmonia cache and `git-mirror` stay current, then `michael`, then workstations `francis`, `agnes`, `jerome`), skipping sleeping/offline hosts cleanly with a clear summary.
- **Non-Goals:**
  - Replacing the automated Monday `flake-update.yml` workflow.
  - Re-implementing host canary, rollback, TPM, or Hermes runtime-leaf logic inside the script (delegated to each host's `nixos-auto-update.service`).
  - Supporting `therese` live ISO deployment (ISO-only host; evaluated in the pre-push gate only).

## Constraints

- Bash script using `#! /usr/bin/env nix-shell` matching `scripts/deploy_host` and `scripts/reboot_host`.
- Must pass `shellcheck` and `shfmt -i 2 -ci` enforced by `.github/workflows/ci.yml`.
- Must use each user's configured Git SSH commit signing and push cleanly over existing `origin` remote.
- Must handle running directly on one of the fleet hosts (e.g., `francis`) without SSHing to itself.
- Must abort before updating/committing `flake.lock` if the local git tree is dirty or not synced cleanly on `master` (unless `--no-lock`).

## Approaches Considered

1. **Local `./scripts/update_fleet` orchestrator (Selected):** Runs `flake.lock` update, real host build verification, git commit/push, and ordered remote `nixos-auto-update.service` triggers locally using existing hardware/Harmonia cache/remote builders. Avoids GitHub Actions runner limits and keeps `master` clean from broken upstream bumps.
2. **Trigger `flake-update.yml` via `gh` + `./scripts/deploy_fleet`:** Still bound by GitHub Actions runner eval-only checks unless CI builds multi-hour desktop closures.
3. **Host `flake.lock` updater on `zita`:** Would require granting `zita` write push access to `nixcfg` on GitHub.

## Decided Behavior

- **Default mode:** On clean `master` (fast-forwarded to `origin/master`), update `flake.lock`, run `nix flake check` and build target host closures (`zita michael francis agnes jerome` + eval `therese`), commit `chore(flake): update inputs in flake.lock` and push `origin/master` if `flake.lock` changed, then trigger `sudo systemctl start nixos-auto-update.service` on reachable hosts in order `zita michael francis agnes jerome`.
- **CLI flags:**
  - `--input NAME` (repeatable): update only named flake input(s).
  - `--no-lock`: skip `nix flake update` and commit/push; only verify/roll out current `master` (or local checkout with `--skip-build-check`).
  - `--hosts "h1 h2"`: comma- or space-separated subset of deployable hosts (default: `zita michael francis agnes jerome`).
  - `--skip-build-check`: skip `nix flake check` and pre-push host `nix build` gate.
  - `--lock-only`: update, verify, commit, and push `flake.lock` without triggering host updates.
  - `--pr`: push branch `chore/flake-update-<YYYYMMDD-HHMMSS>` and create a PR via `gh pr create` instead of committing/pushing directly to `master`.
  - `--keep-lock`: keep the modified `flake.lock` in working tree if pre-push verification fails (default restores `flake.lock` cleanly).
  - `--tailnet DOMAIN`: Tailscale DNS suffix for remote hosts (default: `gentoo-humboldt.ts.net`, with `.skylab.home` fallback for LAN hosts if unresolved).
  - `-u, --user USER`: SSH user for remote hosts (default: `$USER`).
  - `--dry-run`: print planned commands without mutating `flake.lock`, git, or remote hosts.
  - `-h, --help`: usage text.
