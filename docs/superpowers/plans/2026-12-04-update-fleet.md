# Fleet Update Orchestrator (`scripts/update_fleet`) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add `scripts/update_fleet` so the operator can update `flake.lock` (all inputs or targeted inputs), validate `nix flake check` and host closures before pushing, commit/push to `master` (or PR), and trigger immediate `nixos-auto-update.service` runs across reachable fleet hosts.

**Architecture:** Single bash script (`scripts/update_fleet`) modeled after `scripts/deploy_host` and `scripts/reboot_host` using a `nix-shell` shebang. Runs local preflight checks, updates `flake.lock` cleanly with rollback on failed build validation, pushes verified commits, and sequentially dispatches `nixos-auto-update.service` across reachable hosts (`zita` first, then `michael`, then workstations).

**Tech Stack:** Bash (`set -euo pipefail`), `nix`, `git`, `openssh`, `gh`, `coreutils`, `shellcheck`, `shfmt`.

**Spec:** `docs/superpowers/specs/2026-12-04-update-fleet-design.md`

## Global Constraints

- Nix-shell shebang `#! /usr/bin/env nix-shell` + `#! nix-shell -i bash -p bash coreutils git openssh gh nix` + `# shellcheck shell=bash`.
- Must pass `shellcheck scripts/update_fleet` and `shfmt -d -i 2 -ci scripts/update_fleet`.
- Host rollout order defaults to `zita michael francis agnes jerome`; `therese` is never deployed (`isoImage` evaluated only).
- Local checkout on `master` must be clean and synced with `origin/master` before lock/commit unless `--no-lock` or `--dry-run`.
- `flake.lock` is restored on pre-push validation failure unless `--keep-lock` is set.
- Reachable host SSH check uses short timeout; offline/sleeping hosts are skipped with warning (`SKIP`) rather than aborting remaining hosts, while a failure on a reachable host is recorded and exits non-zero at summary.

## Review Focus

- **Uncommitted changes / detached HEAD:** Starting on a dirty tree or non-`master` branch must fail early before touching `flake.lock`, so `git checkout -- flake.lock` rollback never discards user edits.
- **No-op lock update:** When `nix flake update` produces no `flake.lock` diff, skip empty commit/push cleanly and still proceed to fleet rollout (or skip rollout if `--lock-only`) without erroring on `git commit`.
- **Self-targeting host:** When `update_fleet` runs locally on `francis` (or another fleet host), `francis` must run `sudo systemctl start nixos-auto-update.service` directly instead of `ssh -t` to itself.
- **Offline workstations (`agnes`/`jerome`) vs reachable failure (`michael`/`francis`):** Unreachable SSH (`ConnectTimeout=5`) logs `SKIPPED (offline)` and keeps going, whereas a reachable host whose `nixos-auto-update.service` fails logs `FAILED` and returns exit code `1` at the end.
- **Interrupted build / Ctrl-C cleanup:** Trap `EXIT`/`INT`/`TERM` restores `flake.lock` if validation was aborted mid-build (unless `--keep-lock` or already committed).

---

### Task 1: Implement CLI argument parsing, preflight, lock update, and validation gate

**Files:**
- Create: `scripts/update_fleet`

**Interfaces:**
- Produces CLI: `scripts/update_fleet [--input NAME]... [--no-lock] [--hosts LIST] [--skip-build-check] [--lock-only] [--pr] [--keep-lock] [--tailnet DOMAIN] [-u USER] [--dry-run] [-h|--help]`
- Internal helpers used by Task 2: `resolve_host_addr(host)`, `is_local_host(host)`, `run_or_dry(...)`, `cleanup_lock_on_error()`

- [ ] **Step 1: Write failing verification harness in `/tmp/test_update_fleet.sh` covering CLI parsing, `--dry-run`, dirty-tree rejection, and failed-build `flake.lock` restoration**

```bash
#!/usr/bin/env bash
set -euo pipefail
# Runs scripts/update_fleet against an isolated temporary git repo with mocked nix/git/ssh/gh shims.
```

Expected: FAIL because `scripts/update_fleet` does not exist yet.

- [ ] **Step 2: Create `scripts/update_fleet` with nix-shell header, option parser, preflight (`master` + clean tree + `secrets/` check), lock update + `EXIT` rollback trap, `nix flake check` + host closure build gate, and `master` / `--pr` commit-and-push logic**

Key details:
- Unknown flags or unknown host names fail fast with non-zero exit before mutating `flake.lock`.
- `--hosts` splits commas and spaces and validates each host against `zita michael francis agnes jerome`.
- Build gate evaluates `.#nixosConfigurations.therese.config.system.build.isoImage.drvPath` and builds `.#nixosConfigurations.<host>.config.system.build.toplevel` (no-link) for the selected deploy hosts (plus `--option fallback true`).
- Before staging/committing, verify only `flake.lock` changed; commit with `chore(flake): update inputs in flake.lock` (matching `flake-update.yml`) and push `origin/master` (or create branch `chore/flake-update-<timestamp>` + `gh pr create --auto --merge` / PR creation with `--pr`).

- [ ] **Step 3: Run `chmod +x scripts/update_fleet`, `shellcheck`, `shfmt -d -i 2 -ci`, and Task 1 mock tests**

Run: `shellcheck scripts/update_fleet && shfmt -d -i 2 -ci scripts/update_fleet && ./scripts/update_fleet --help`
Expected: Exit 0, clean lint/format, help printed.

---

### Task 2: Implement ordered fleet rollout (`zita` first, offline-safe SSH dispatch, summary report) and full verification

**Files:**
- Modify: `scripts/update_fleet`

**Interfaces:**
- Consumes: `TARGET_HOSTS`, `TAILNET`, `REMOTE_USER`, `DRY_RUN`, `LOCK_ONLY` from Task 1.

- [ ] **Step 1: Expand `/tmp/test_update_fleet.sh` with assertions for rollout ordering (`zita` before `michael`/`francis`), local host execution without SSH, offline host skipping (`exit 0` when `agnes`/`jerome` offline), and reachable host failure (`exit 1` with summary)**

- [ ] **Step 2: Implement `trigger_host_update(host)` and fleet summary table in `scripts/update_fleet`**

Key details:
- For each host in `TARGET_HOSTS`:
  - If `is_local_host "$host"`, run `sudo systemctl start nixos-auto-update.service`.
  - Otherwise resolve SSH target (`<host>.<tailnet>`, falling back to `<host>.skylab.home` / `<host>` if SSH probe fails on `.ts.net`), check reachability via `ssh -o BatchMode=yes -o ConnectTimeout=5 <target> true`:
    - Unreachable: warn and mark `SKIPPED (unreachable)`.
    - Reachable: run `ssh -t -o ConnectTimeout=10 <target> "sudo systemctl start nixos-auto-update.service"` and mark `UPDATED` or `FAILED`.
- Print final aligned summary (`UPDATED`, `SKIPPED`, `FAILED`) and exit `1` if any reachable host failed (`0` if all reachable hosts succeeded).

- [ ] **Step 3: Format with `shfmt -w -i 2 -ci scripts/update_fleet`, run `shellcheck`, run full mock test suite, and test `./scripts/update_fleet --dry-run --no-lock` against the real `nixcfg` repo**

Run: `shellcheck scripts/update_fleet && shfmt -d -i 2 -ci scripts/update_fleet && bash /tmp/test_update_fleet.sh && ./scripts/update_fleet --dry-run --no-lock`
Expected: All lint checks, mock tests (all 5 Review Focus cases covered), and real `--dry-run` pass with exit 0. Clean up `/tmp/test_update_fleet.sh`.

- [ ] **Step 4: Commit design doc, plan, and `scripts/update_fleet` on `feat/update-fleet`**

```bash
git add docs/superpowers/specs/2026-12-04-update-fleet-design.md docs/superpowers/plans/2026-12-04-update-fleet.md scripts/update_fleet
git commit -m "feat(scripts): add update_fleet on-demand flake and fleet updater"
```

---

## Self-Review

1. **Spec coverage:** Every spec section (CLI flags, preflight, lock update, pre-push validation + rollback, master/`--pr` push, ordered host rollout via `nixos-auto-update.service`, offline skipping) maps to Task 1 or Task 2.
2. **Step scan:** Every step specifies exact interfaces, commands, and checkable expectations without vague placeholders.
3. **Review Focus:** All 5 edge cases (dirty tree, no-op lock, self-host execution, offline skip vs reachable failure, interrupted build rollback trap) are explicitly pinned with mocked verification.
