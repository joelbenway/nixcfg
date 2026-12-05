# Design: Brother MFC-J1010DW Cross-VLAN & Tailscale Access

**Date:** 2026-12-05
**Status:** Approved

## Intent & Why

The Brother MFC-J1010DW printer/scanner sits on the quarantined `iot` VLAN (`192.168.69.0/24`). Devices on `skylab` (`192.168.77.0/24`), `skynet` (`192.168.62.0/24`), and the `tailscale` overlay (`100.64.0.0/10`) should be able to reach it seamlessly—with zero-config mDNS autodiscovery on `skylab` and `skynet`, and reliable unicast reachability over Tailscale without exposing the rest of the `iot` VLAN.

## Goals, Non-Goals & Anti-Goals

- **Goals:**
  - Pin the Brother MFC-J1010DW (`f0:a6:54:67:b1:56`) to a static DHCP reservation (`192.168.69.50`) and DNS name (`printer.iot.home`).
  - Enable cross-VLAN mDNS autodiscovery (AirPrint, IPP Everywhere, eSCL/AirScan) between `iot`, `skylab`, and `skynet` via Avahi reflection on `michael`.
  - Allow Tailscale devices to reach only the printer's `/32` IP (`192.168.69.50/32`) via `michael` subnet routing and nftables forwarding.
  - Pre-register the printer and eSCL/AirScan SANE backend on NixOS workstations so printing and scanning work over Tailscale without mDNS.
- **Non-Goals:**
  - Opening the entire `192.168.69.0/24` `iot` subnet to Tailscale.
  - Running a CUPS print relay on `zita` or `michael`.
  - Unicast Wide-Area DNS-SD (`PTR`/`SRV`/`TXT` records) for remote mDNS simulation.
- **Anti-Goals:**
  - Weakening `skynet` -> `skylab` isolation or `iot` -> `skylab`/`skynet`/`mgmt` isolation.
  - Exposing Avahi mDNS reflection on `wanInterface`, `lanInterface` (`mgmt`), `oob`, or `tailscale0`.

## Constraints & Current State

- **Printer identity (verified live):** Brother MFC-J1010DW at MAC `f0:a6:54:67:b1:56` (currently leased `192.168.69.111`), exposing IPP/IPPS (`631`), HTTP/HTTPS (`80`/`443`), and Mopria-certified eSCL (`/eSCL/ScannerCapabilities`).
- **Router firewall ([hosts/michael/routing.nix](../../hosts/michael/routing.nix)):**
  - `skylab -> iot` and `skynet -> iot` forward traffic is already accepted.
  - `tailscale0 -> iot` forwarding is currently dropped; `tailscale-exit` `postrouting` already masquerades `iifname "tailscale0" oifname != "tailscale0"`.
  - `extraInputRules` drops `iot` and `skynet` packets not addressed to their respective router gateway IPs (`192.168.69.1` / `192.168.62.1`), and `allowedUDPPorts` is forced empty—so multicast mDNS (`224.0.0.251:5353`) would be dropped unless explicitly accepted before those rules.
- **mDNS on `michael`:** `services.avahi` is not enabled on `michael` (despite being mentioned in [docs/architecture/network-routing.md](../../docs/architecture/network-routing.md)). In this repo's NixOS release, reflector settings live under `services.avahi.settings.reflector.enable-reflector` and `services.avahi.settings.server.allow-interfaces`.
- **Tailscale:** `michael` only advertises `192.168.77.0/24`, and `tailscale.acceptRoutes` defaults to `false` on workstations. mDNS multicast (`224.0.0.251`) cannot traverse Tailscale's L3 tunnel. Adding `192.168.69.50/32` requires route approval in the Tailscale Admin Console unless auto-approvers are configured.

## Approaches Considered

1. **Avahi mDNS reflector on `michael` + Static IP/DNS + `/32` Tailscale route (Selected):** Gives true zero-config AirPrint/IPP/eSCL autodiscovery on `skylab` and `skynet`, isolates Tailscale access to `192.168.69.50/32`, and gives NixOS workstations out-of-the-box Tailscale printing via `hardware.printers.ensurePrinters`.
2. **Approach 1 + Unicast Wide-Area DNS-SD in Pi-hole:** Brittle OS/client support (Linux CUPS/Avahi and Android typically ignore it without client tweaks).
3. **Shared CUPS server on `zita` or `michael`:** Breaks direct AirPrint/eSCL scanning and violates `skynet -> skylab` quarantine if guests hit `zita`.

## Decided Design

1. **Static DHCP & DNS ([hosts/michael/dns.nix](../../hosts/michael/dns.nix)):** *(Call: assign `.50` outside the `.100–.250` DHCP pool, matching infrastructure conventions)*
   - Add `dhcp-host=f0:a6:54:67:b1:56,192.168.69.50,printer,infinite` so `printer.iot.home` (and `printer.home` via `expand-hosts`) resolves to `192.168.69.50`.
2. **mDNS Reflection ([hosts/michael/default.nix](../../hosts/michael/default.nix)):**
   - Enable `services.avahi` on `michael` with `settings.server.allow-interfaces = [network.vlans.skylab.interface network.vlans.skynet.interface network.vlans.iot.interface]` and `settings.reflector.enable-reflector = true`.
3. **Firewall Rules ([hosts/michael/routing.nix](../../hosts/michael/routing.nix)):**
   - In `extraInputRules` (before the `iot`/`skynet` `ip daddr != routerIp drop` rules), accept `udp dport 5353 ip daddr 224.0.0.251` on `skylab`, `skynet`, and `iot`.
   - In `extraForwardRules`, accept `iifname "tailscale0" oifname "${network.vlans.iot.interface}" ip daddr 192.168.69.50`.
4. **Tailscale Routing ([hosts/michael/default.nix](../../hosts/michael/default.nix), [hosts/common/workstation.nix](../../hosts/common/workstation.nix)):**
   - Extend `tailscale.advertiseRoutes` on `michael` to `["192.168.77.0/24" "192.168.69.50/32"]`.
   - Set `tailscale.acceptRoutes = true` in `hosts/common/workstation.nix`.
5. **Workstation Printer & Scanner ([hardware/printer.nix](../../hardware/printer.nix)):** *(Call: include SANE/AirScan since `modules/plasma.nix` already installs `skanpage` when `hardware.sane.enable` is true)*
   - Declare `Brother_MFC_J1010DW` in `hardware.printers.ensurePrinters` with `deviceUri = "ipp://printer.iot.home/ipp/print"` and `model = "everywhere"`.
   - Enable `hardware.sane = { enable = true; extraBackends = [pkgs.sane-airscan]; };`.
6. **Documentation ([docs/architecture/network-architecture.md](../../docs/architecture/network-architecture.md)):**
   - Update Tailscale/firewall/DHCP documentation to reflect `192.168.69.50/32` and Avahi reflection.

## Verification & Rollout Notes

- Validate `nix flake check` and build `michael` and workstation configurations.
- After deploying `michael`, approve `192.168.69.50/32` in Tailscale Admin Console (if not auto-approved) and power-cycle/reconnect the printer Wi-Fi so it picks up `192.168.69.50`.
- Verify `avahi-browse -rt _ipp._tcp` from `skylab`/`skynet`, and verify IPP/HTTP/eSCL reachability to `printer.iot.home` from `skylab`, `skynet`, and over Tailscale.
