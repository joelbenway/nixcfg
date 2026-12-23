# nixcfg TODO

## Upstream & Packaging Fixes

- [x] **Remove `pihole-ftl` GCC 15 overlay on `michael`**:
  - **Context**: In `hosts/michael/dns.nix`, an overlay passed `-Wno-error=unused-but-set-variable` to `pihole-ftl` because upstream Pi-hole FTL 6.7.1 failed under GCC 15 with `-Werror`.
  - **Done**: Removed once `pihole-ftl` 6.9 landed in `flake.lock` with a binary substitute on `cache.nixos.org` (`/nix/store/dw67mb7535qdr8kf01xz3bm1wzsfrf54-pihole-ftl-6.9`).

- [ ] **Remove `pihole` `database_migration` overlay on `michael`**:
  - **Context**: In `hosts/michael/dns.nix`, `nixpkgs.overlays` still patches `advanced/Scripts/database_migration/*.sh` because nixpkgs `pihole.preFixup` (6.6) only patches `advanced/Scripts/*.sh`, leaving `/etc/.pihole` unpatched in migration scripts (breaks v20 → v21 gravity upgrade).
  - **Action**: Once upstream nixpkgs patches `database_migration/*.sh` and a binary substitute is available on `cache.nixos.org`, remove `nixpkgs.overlays` from `hosts/michael/dns.nix`.
