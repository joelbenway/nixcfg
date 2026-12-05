# Brother MFC-J1010DW Cross-VLAN & Tailscale Access Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Enable mDNS autodiscovery and printing/scanning access to the Brother MFC-J1010DW on `iot` (`192.168.69.50`) from `skylab`, `skynet`, and `tailscale`.

**Architecture:** Pin the Brother MFC-J1010DW (`f0:a6:54:67:b1:56`) to static IP `192.168.69.50` (`printer.iot.home`) in `michael`'s Pi-hole/dnsmasq config, run Avahi's mDNS reflector on `michael` strictly across `skylab`/`skynet`/`iot` with nftables UDP 5353 rules, and expose only `192.168.69.50/32` over Tailscale while pre-registering the IPP printer and `sane-airscan` on workstations.

**Tech Stack:** NixOS (`nixpkgs` unstable), Pi-hole FTL / `dnsmasq`, Avahi (`services.avahi.settings`), `nftables`, Tailscale, CUPS (`hardware.printers`), SANE (`sane-airscan`), `alejandra`, `statix`, `nix flake check`.

**Spec:** `docs/superpowers/specs/2026-12-05-brother-printer-access-design.md`

## Global Constraints

- Printer MAC is `f0:a6:54:67:b1:56`; static IP is `192.168.69.50` (outside the `.100–.250` DHCP pool); static DNS names are `printer.iot.home` and `printer.home`.
- Avahi on `michael` must restrict `allow-interfaces` strictly to `enp4s0.77` (`skylab`), `enp4s0.62` (`skynet`), and `enp4s0.69` (`iot`), with `use-ipv6 = false`.
- `tailscale0` -> `iot` forwarding on `michael` must be restricted strictly to `ip daddr 192.168.69.50` (never the whole `192.168.69.0/24` subnet).
- Do not break `iot`/`skynet` router input isolation (`ip daddr != routerIp drop`) or weaken `skynet -> skylab` quarantine.
- All Nix files must pass `alejandra --check .` and `statix check .`, and the flake must pass `nix flake check --show-trace` plus host evaluations (`agnes`, `francis`, `jerome`, `michael`, `therese`, `zita`).

## Review Focus

- **Multicast mDNS blocked by `iot`/`skynet` drop rules:** `hosts/michael/routing.nix` drops `iot`/`skynet` input not matching `routerIp`, and forces `allowedUDPPorts = []`. Multicast `224.0.0.251:5353` must be accepted *before* the `ip daddr != routerIp drop` rules, and unicast `udp dport 5353` *after* them.
- **DNS resolution while printer sleeps:** Relying solely on `dhcp-host` hostname registration can drop DNS when a lease isn't renewed yet; pairing `dhcp-host=f0:a6:54:67:b1:56,192.168.69.50,infinite` with an explicit `host-record=printer.iot.home,printer.home,192.168.69.50` ensures 24/7 resolution.
- **CUPS `lpadmin -m everywhere` boot failure when off-LAN:** `hardware.printers.ensurePrinters` runs `lpadmin` synchronously in `cups.service` `postStart`, and `-m everywhere` probes the printer over the network. Use local PPD `drv:///cupsfilters.drv/pwgrast.ppd` ("Generic IPP Everywhere Printer") so activation succeeds offline or away from home.
- **Avahi IPv6 link-local leakage:** Leave `services.avahi.settings.server.use-ipv6 = false` on `michael` so it doesn't reflect unreachable IPv6 addresses across IPv4-only VLANs.
- **Scanning over Tailscale without mDNS:** Enabling `hardware.sane` with `sane-airscan` handles LAN mDNS eSCL discovery, while `/etc/sane.d/airscan.conf` `[devices]` entry `"Brother MFC-J1010DW" = http://printer.iot.home/eSCL` enables scanning over Tailscale too.

---

### Task 1: Configure `michael` static DHCP/DNS, Avahi mDNS reflector, firewall rules, and `/32` Tailscale route

**Files:**
- Modify: `hosts/michael/dns.nix:69-114`
- Modify: `hosts/michael/default.nix:63-66`
- Modify: `hosts/michael/routing.nix:69-103`

**Interfaces:**
- Produces static printer endpoint: `192.168.69.50` (`printer.iot.home`, `printer.home`) advertised to Tailscale as `192.168.69.50/32` and mDNS-reflected across `skylab`, `skynet`, and `iot`.

- [ ] **Step 1: Add static DHCP reservation and DNS host-record in `hosts/michael/dns.nix`**

In `services.pihole-ftl.settings.misc.dnsmasq_lines`:
- Add `"dhcp-host=f0:a6:54:67:b1:56,192.168.69.50,infinite"` near the existing static DHCP reservation (`zyxel-ap`).
- Add `"host-record=printer.iot.home,printer.home,192.168.69.50"` alongside the static DNS records so `printer.iot.home` and `printer.home` always resolve even before DHCP lease renewal or while the printer is asleep.

- [ ] **Step 2: Enable Avahi mDNS reflector and `/32` Tailscale route in `hosts/michael/default.nix`**

- Update `tailscale.advertiseRoutes` to `["192.168.77.0/24" "192.168.69.50/32"]`.
- Add `services.avahi`:
  - `enable = true;`
  - `openFirewall = false;` (handled explicitly per-interface in `routing.nix`)
  - `settings.server.allow-interfaces = [network.vlans.skylab.interface network.vlans.skynet.interface network.vlans.iot.interface];`
  - `settings.server.use-ipv6 = false;`
  - `settings.reflector.enable-reflector = true;`

- [ ] **Step 3: Update `extraInputRules` and `extraForwardRules` in `hosts/michael/routing.nix`**

- In `extraInputRules`, *before* the `ip daddr != "${network.vlans.*.routerIp}" drop` lines, accept mDNS multicast:
  `iifname {"${network.vlans.skylab.interface}", "${network.vlans.skynet.interface}", "${network.vlans.iot.interface}"} ip daddr 224.0.0.251 udp dport 5353 accept`
- In `extraInputRules`, *after* those drop lines, accept unicast UDP 5353 to the VLAN's own gateway IP:
  `iifname {"${network.vlans.skylab.interface}", "${network.vlans.skynet.interface}", "${network.vlans.iot.interface}"} udp dport 5353 accept`
- In `extraForwardRules`, allow Tailscale clients to reach only the printer IP on `iot`:
  `iifname "tailscale0" oifname "${network.vlans.iot.interface}" ip daddr 192.168.69.50 accept`

- [ ] **Step 4: Verify `michael` evaluation, lint, and build**

Run:
```bash
alejandra --check hosts/michael/dns.nix hosts/michael/default.nix hosts/michael/routing.nix
statix check hosts/michael
nix eval --json .#nixosConfigurations.michael.config.tailscale.advertiseRoutes
nix eval --json .#nixosConfigurations.michael.config.services.avahi.settings.reflector
nix eval --json .#nixosConfigurations.michael.config.services.avahi.settings.server.allow-interfaces
nix build --no-link .#nixosConfigurations.michael.config.system.build.toplevel
```
Expected:
- `advertiseRoutes` outputs `["192.168.77.0/24","192.168.69.50/32"]`
- `reflector` outputs `{"enable-reflector":true}`
- `allow-interfaces` outputs `["enp4s0.77","enp4s0.62","enp4s0.69"]`
- `michael` closure builds cleanly with exit code 0.

- [ ] **Step 5: Commit Task 1**

```bash
git add hosts/michael/dns.nix hosts/michael/default.nix hosts/michael/routing.nix
git commit -m "feat(michael): reflect mDNS across VLANs and route printer over tailscale"
```

---

### Task 2: Enable Tailscale route acceptance and declarative printer/scanner on workstations

**Files:**
- Modify: `hosts/common/workstation.nix:88`
- Modify: `hardware/printer.nix:1-12`

**Interfaces:**
- Consumes `192.168.69.50/32` Tailscale route and `printer.iot.home` DNS record from Task 1.

- [ ] **Step 1: Enable `tailscale.acceptRoutes = true` in `hosts/common/workstation.nix`**

Update the `tailscale` block in `hosts/common/workstation.nix` so workstations (`francis`, `agnes`, `jerome`) accept advertised subnet routes:
```nix
tailscale = {
  acceptDns = true;
  acceptRoutes = true;
};
```

- [ ] **Step 2: Configure declarative CUPS printer and eSCL/AirScan SANE backend in `hardware/printer.nix`**

Change `hardware/printer.nix` signature from `_: {` to `{pkgs, ...}: {` and configure:
- Keep existing `services.printing.enable = true;` and `services.avahi = { enable = true; nssmdns4 = true; openFirewall = true; };`
- Add `hardware.printers`:
  - `ensureDefaultPrinter = "Brother_MFC_J1010DW";`
  - `ensurePrinters` containing one entry:
    - `name = "Brother_MFC_J1010DW";`
    - `description = "Brother MFC-J1010DW";`
    - `location = "Home (IoT VLAN)";`
    - `deviceUri = "ipp://printer.iot.home/ipp/print";`
    - `model = "drv:///cupsfilters.drv/pwgrast.ppd";`
- Add `hardware.sane`:
  - `enable = true;`
  - `extraBackends = [pkgs.sane-airscan];`
- Add `environment.etc."sane.d/airscan.conf".text`:
  ```ini
  [devices]
  "Brother MFC-J1010DW" = http://printer.iot.home/eSCL
  ```

- [ ] **Step 3: Verify workstation evaluation, lint, and build**

Run:
```bash
alejandra --check hosts/common/workstation.nix hardware/printer.nix
statix check hosts/common/workstation.nix hardware/printer.nix
nix eval --json .#nixosConfigurations.francis.config.tailscale.acceptRoutes
nix eval --json .#nixosConfigurations.francis.config.hardware.printers.ensurePrinters
nix eval --json .#nixosConfigurations.francis.config.hardware.sane.enable
nix build --no-link .#nixosConfigurations.francis.config.system.build.toplevel
```
Expected:
- `acceptRoutes` is `true`, `hardware.sane.enable` is `true`, `ensurePrinters` lists `Brother_MFC_J1010DW` with `deviceUri = "ipp://printer.iot.home/ipp/print"` and `model = "drv:///cupsfilters.drv/pwgrast.ppd"`.
- `francis` closure builds cleanly with exit code 0.

- [ ] **Step 4: Commit Task 2**

```bash
git add hosts/common/workstation.nix hardware/printer.nix
git commit -m "feat(workstation): accept tailscale routes and configure Brother printer/scanner"
```

---

### Task 3: Update network architecture docs and run full repo CI checks

**Files:**
- Modify: `docs/architecture/network-architecture.md:109,165-183`
- Modify: `docs/architecture/network-routing.md:64-68`

- [ ] **Step 1: Update `docs/architecture/network-architecture.md` and `docs/architecture/network-routing.md`**

- In `docs/architecture/network-architecture.md`:
  - Note the static IoT reservation `192.168.69.50` (`printer.iot.home` — Brother MFC-J1010DW) under Static Infrastructure Reservations.
  - Update the Firewall Zones table to reflect `Tailscale Overlay --> IoT Printer (192.168.69.50/32) --> ACCEPT (Subnet Route)` and `Skylab/Skynet/IoT <--> Avahi mDNS Reflector (UDP 5353) --> ACCEPT`.
- In `docs/architecture/network-routing.md`:
  - Update line 67 (`IoT (VLAN 69 - Untrusted)`) to accurately state that Avahi mDNS reflection runs on `michael` across `skylab`, `skynet`, and `iot` (`enp4s0.77`, `enp4s0.62`, `enp4s0.69`).

- [ ] **Step 2: Run full CI check suite across the entire repository**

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
Expected: All format, lint, flake, and host evaluation checks exit 0.

- [ ] **Step 3: Commit Task 3**

```bash
git add docs/architecture/network-architecture.md docs/architecture/network-routing.md
git commit -m "docs(network): document printer static IP, Avahi reflector, and Tailscale /32 route"
```

---

## Post-Deployment Checklist (Manual / Live Network)

After deploying `michael` (and workstations):
1. Approve the new `192.168.69.50/32` subnet route for `michael` in the Tailscale Admin Console (`https://login.tailscale.com/admin/machines`) if not auto-approved by ACLs.
2. Power-cycle or reconnect the Brother MFC-J1010DW Wi-Fi so it renews DHCP and moves from `192.168.69.111` to `192.168.69.50`.
3. Verify live:
   - From `skylab`: `avahi-browse -rt _ipp._tcp` discovers the Brother, `lpstat -s` shows `Brother_MFC_J1010DW`, and `scanimage -L` finds the eSCL scanner.
   - From `skynet`: phones/laptops autodiscover the printer via AirPrint / IPP Everywhere.
   - From `tailscale` (off-LAN or tethered): `ping 192.168.69.50`, `curl -I http://192.168.69.50/`, `lpstat -s`, and `scanimage -L` succeed while other `192.168.69.x` IPs remain unreachable. (Optional: add Split DNS for `iot.home` -> `michael` in Tailscale Admin Console if you also want `printer.iot.home` off-LAN without exit-node mode.)
