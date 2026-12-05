# Copyright (c) Joel Benway
# SPDX-License-Identifier: MIT
{
  config,
  lib,
  pkgs,
  ...
}: let
  network = import ./network.nix;
  fleetNetwork = import (lib.custom.relativeToRoot "data/network.nix");
  ports = import (lib.custom.relativeToRoot "data/ports.nix");
  servicesCatalog = import (lib.custom.relativeToRoot "data/services.nix");
  piholeGroups = import ./pihole-groups.nix {inherit lib;};
  vlanList = builtins.attrValues network.vlans;
in {
  impermanence.directories = [
    "/var/lib/pihole"
    "/var/lib/unbound"
  ];

  nixpkgs.overlays = [
    (_final: prev: {
      # Nixpkgs 27.05's pihole preFixup only patches advanced/Scripts/*.sh,
      # leaving /etc/.pihole unpatched in database_migration/*.sh (breaks v20 -> v21 gravity upgrade).
      pihole = prev.pihole.overrideAttrs (old: {
        preFixup =
          ''
            scriptsDir="$out/share/pihole"
            substituteInPlace "$scriptsDir"/advanced/Scripts/database_migration/*.sh \
              --replace-quiet /etc/.pihole "$scriptsDir" \
              --replace-quiet /opt/pihole "$scriptsDir/advanced/Scripts"
          ''
          + (old.preFixup or "");
      });
      pihole-ftl = prev.pihole-ftl.overrideAttrs (old: {
        env.NIX_CFLAGS_COMPILE = (old.env.NIX_CFLAGS_COMPILE or "") + " -Wno-error=unused-but-set-variable";
      });
    })
  ];

  services = {
    pihole-ftl = {
      enable = true;
      openFirewallDNS = false;
      openFirewallDHCP = false;
      settings = {
        dns = {
          upstreams = ["127.0.0.1#${toString ports.unbound.internal}"];
          listeningMode = "ALL";
        };
        dhcp = {
          active = true;
          start = "${network.mgmt.subnet}.10";
          end = "${network.mgmt.subnet}.50";
          router = network.mgmt.routerIp;
          netmask = "255.255.255.0";
          leaseTime = "24h";
        };
        misc = {
          dnsmasq_lines =
            [
              # Management LAN interface
              "dhcp-range=tag:${network.lanInterface},${network.mgmt.subnet}.10,${network.mgmt.subnet}.50,255.255.255.0,24h"
              "dhcp-option=tag:${network.lanInterface},option:router,${network.mgmt.routerIp}"
              "dhcp-option=tag:${network.lanInterface},option:dns-server,${network.mgmt.routerIp}"
              "dhcp-option=tag:${network.lanInterface},option:domain-name,${network.mgmt.name}.home"
              "domain=${network.mgmt.name}.home,${network.mgmt.subnet}.0/24"

              # Static reservation for Zyxel AP
              "dhcp-host=80:ea:0b:4b:b2:bb,${network.ap.ip},zyxel-ap,infinite"

              # Static reservation for Brother MFC-J1010DW printer on IoT VLAN
              "dhcp-host=f0:a6:54:67:b1:56,192.168.69.50,infinite"
            ]
            ++ (lib.concatMap (vlan: [
                "dhcp-range=tag:${vlan.interface},${vlan.subnet}.100,${vlan.subnet}.250,255.255.255.0,24h"
                "dhcp-option=tag:${vlan.interface},option:router,${vlan.routerIp}"
                "dhcp-option=tag:${vlan.interface},option:dns-server,${vlan.routerIp}"
                "dhcp-option=tag:${vlan.interface},option:domain-name,${vlan.name}.home"
                "domain=${vlan.name}.home,${vlan.subnet}.0/24"
              ])
              vlanList)
            ++ [
              # Match WireGuard tunnel MTU (1420) for IoT DHCP clients
              "dhcp-option=tag:${network.vlans.iot.interface},option:mtu,1420"

              # Never forward plain names (without a dot) to upstream resolvers
              "domain-needed"

              # Never forward reverse lookups for private address ranges upstream
              "bogus-priv"

              # Never forward queries for local domains upstream
              "local=/home/"
              "local=/skylab.home/"
              "local=/skynet.home/"
              "local=/iot.home/"
              "local=/mgmt.home/"

              # Automatically expand simple hostnames to include the domain
              "expand-hosts"

              # Forward Tailscale MagicDNS queries from Pi-hole to Tailscale Quad-100 resolver
              "server=/${config.tailscale.tailnet}/100.100.100.100"
              "server=/100.in-addr.arpa/100.100.100.100"

              # Static DNS host records for trusted LAN infrastructure and IoT printer
              "host-record=printer.iot.home,printer.home,192.168.69.50"
            ]
            ++ (lib.mapAttrsToList (
                name: host: "host-record=${name},${host.fqdn},${name}.home,${host.ip}"
              )
              fleetNetwork.hosts)
            ++ (lib.mapAttrsToList (
                _: svc: "cname=${svc.domain},${fleetNetwork.hosts.zita.fqdn}"
              )
              servicesCatalog);
        };
      };
      lists = piholeGroups.allLists;
    };

    pihole-web = {
      enable = true;
      ports = [80];
    };

    hnsd = {
      enable = true;
    };

    unbound = {
      enable = true;
      settings = {
        server = {
          interface = ["127.0.0.1"];
          port = ports.unbound.internal;
          do-ip4 = true;
          do-ip6 = false;
          do-udp = true;
          do-tcp = true;
          harden-dnssec-stripped = true;
          # Avoid false SERVFAILs on asymmetric parent/child NS delegations in recursive mode
          harden-referral-path = false;
          qname-minimisation = true;
          root-hints = "${pkgs.dns-root-data}/root.hints";
          cache-min-ttl = 300;
          cache-max-ttl = 86400;
          prefetch = true;
          num-threads = 4;
          domain-insecure = [
            "home"
            "skylab.home"
            "skynet.home"
            "iot.home"
            "mgmt.home"
            "internal"
            "local"
            config.tailscale.tailnet
          ];
          private-domain = [
            "home"
            "skylab.home"
            "skynet.home"
            "iot.home"
            "mgmt.home"
            "internal"
            "local"
            config.tailscale.tailnet
          ];
        };
      };
    };
  };

  systemd.services.unbound = {
    # Let WAN qdisc/IFB setup settle before sending recursive root/DNSKEY probes
    after = ["cake-sqm.service"];
    wants = ["cake-sqm.service"];
  };

  systemd.services.pihole-ftl = {
    after = ["unbound.service"];
    before = ["nss-lookup.target"];
    wants = ["unbound.service" "pihole-ftl-groups.service"];
  };

  systemd.services.pihole-ftl-groups = {
    description = "Pi-hole FTL Group Management Configuration";
    after = ["pihole-ftl-setup.service"];
    wants = ["pihole-ftl-setup.service"];
    wantedBy = ["multi-user.target"];
    serviceConfig = {
      Type = "oneshot";
      User = config.services.pihole-ftl.user;
      Group = config.services.pihole-ftl.group;
    };
    path = with pkgs; [sqlite procps dnsutils];
    script = let
      gravityDb = config.services.pihole-ftl.settings.files.gravity;
      sqlStatements = lib.concatStringsSep "\n" (
        (lib.mapAttrsToList (name: cat: ''
            INSERT OR IGNORE INTO "group" (name, description, enabled)
            VALUES ('${name}', '${lib.replaceStrings ["'"] ["''"] cat.description}', 1);
          '')
          piholeGroups.categories)
        ++ (lib.mapAttrsToList (name: cat: ''
            INSERT OR IGNORE INTO adlist_by_group (adlist_id, group_id)
            SELECT a.id, g.id FROM adlist a, "group" g
            WHERE g.name = '${name}' AND a.address IN (
              ${lib.concatMapStringsSep ",\n            " (it: "'${it.url}'") cat.lists}
            );
          '')
          piholeGroups.categories)
        ++ [
          ''
            DELETE FROM gravity
            WHERE adlist_id IN (
              SELECT a.id FROM adlist a
              WHERE a.address NOT IN (
                ${lib.concatMapStringsSep ",\n                " (it: "'${it.url}'") piholeGroups.allLists}
              )
            );

            DELETE FROM adlist_by_group
            WHERE adlist_id IN (
              SELECT a.id FROM adlist a
              WHERE a.address NOT IN (
                ${lib.concatMapStringsSep ",\n                " (it: "'${it.url}'") piholeGroups.allLists}
              )
            );

            DELETE FROM adlist
            WHERE address NOT IN (
              ${lib.concatMapStringsSep ",\n              " (it: "'${it.url}'") piholeGroups.allLists}
            );

            -- Ensure all configured lists (including Other) are active in the Default group (0)
            INSERT OR IGNORE INTO adlist_by_group (adlist_id, group_id)
            SELECT a.id, 0 FROM adlist a
            WHERE a.address IN (
              ${lib.concatMapStringsSep ",\n              " (it: "'${it.url}'") piholeGroups.allLists}
            );
          ''
        ]
      );
    in ''
      if [ ! -f "${gravityDb}" ]; then
        echo "Gravity database not found at ${gravityDb}, skipping."
        exit 0
      fi

      changed=$(
        sqlite3 "${gravityDb}" << 'EOF'
      PRAGMA busy_timeout = 5000;
      ${sqlStatements}
      SELECT total_changes();
      EOF
      )

      changed=$(printf '%s\n' "$changed" | tail -n1)
      if [ "''${changed:-0}" -gt 0 ] 2>/dev/null; then
        pkill -RTMIN pihole-FTL || true
        # Wait for FTL's background gravity reload to finish holding SHM locks before handoff
        for _ in 1 2 3 4 5 6 7 8 9 10; do
          if dig @127.0.0.1 michael.home +short +time=2 +tries=1 >/dev/null 2>&1; then
            break
          fi
          sleep 1
        done
      fi
      echo "Pi-hole groups configured successfully (changes: ''${changed:-0})."
    '';
  };

  systemd.services.pihole-gravity-update = {
    description = "Update Pi-hole Gravity blocklists from remote sources";
    after = ["network-online.target" "pihole-ftl.service"];
    wants = ["network-online.target"];
    serviceConfig = {
      Type = "oneshot";
      User = config.services.pihole-ftl.user;
      Group = config.services.pihole-ftl.group;
      ExecStart = "${config.services.pihole-ftl.piholePackage}/bin/pihole updateGravity";
    };
  };

  systemd.timers.pihole-gravity-update = {
    description = "Weekly update of Pi-hole blocklist domains";
    wantedBy = ["timers.target"];
    timerConfig = {
      OnCalendar = "Sun *-*-* 04:30:00";
      Persistent = true;
      RandomizedDelaySec = "30m";
    };
  };
}
