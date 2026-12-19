# Copyright (c) Joel Benway
# SPDX-License-Identifier: MIT
{
  config,
  lib,
  pkgs,
  ...
}: let
  ports = import (lib.custom.relativeToRoot "data/ports.nix");
  servicesCatalog = import (lib.custom.relativeToRoot "data/services.nix");
  cfg = config.jellyfin;
  oidcDeps = lib.custom.oidcServiceDeps config cfg.oidc.enable;
  ssoSpecJson = builtins.toJSON {
    dataDir = toString cfg.dataDir;
    pluginDir = "${cfg.oidc.package}/share/jellyfin-plugin-sso";
    inherit (cfg.oidc) providerName oidEndpoint clientId scopes adminRoles;
    clientSecretFile =
      if cfg.oidc.clientSecretFile != null
      then toString cfg.oidc.clientSecretFile
      else null;
  };
  ssoInitScript = pkgs.writeScriptBin "jellyfin-sso-init" ''
    #!${pkgs.python3}/bin/python3
    import json
    import os
    import shutil
    import sys
    import tempfile
    import xml.etree.ElementTree as ET
    from pathlib import Path

    spec = json.loads(Path(${builtins.toJSON (pkgs.writeText "jellyfin-sso-spec.json" ssoSpecJson)}).read_text(encoding="utf-8"))
    secret_file = spec.get("clientSecretFile")
    if not secret_file:
        print("jellyfin-sso-init: clientSecretFile is not configured; skipping SSO setup", file=sys.stderr)
        sys.exit(0)

    try:
        secret = Path(secret_file).read_text(encoding="utf-8").strip()
    except (OSError, UnicodeError) as err:
        print(f"jellyfin-sso-init: cannot read clientSecretFile {secret_file}: {err}; skipping SSO setup", file=sys.stderr)
        sys.exit(0)
    if not secret:
        print(f"jellyfin-sso-init: clientSecretFile {secret_file} is empty; skipping SSO setup", file=sys.stderr)
        sys.exit(0)

    data_dir = Path(spec["dataDir"])
    plugins_root = data_dir / "plugins"
    plugin_dir = plugins_root / "SSO-Auth"
    configs_dir = plugins_root / "configurations"
    tmp_dir = data_dir / ".jellyfin-sso-tmp"

    for d in (plugins_root, plugin_dir, configs_dir):
        d.mkdir(parents=True, exist_ok=True)
        os.chmod(d, 0o750)

    if tmp_dir.exists() or tmp_dir.is_symlink():
        if tmp_dir.is_dir() and not tmp_dir.is_symlink():
            shutil.rmtree(tmp_dir)
        else:
            tmp_dir.unlink()
    tmp_dir.mkdir()
    os.chmod(tmp_dir, 0o750)

    src_dir = Path(spec["pluginDir"])
    src_files = {p.name: p for p in src_dir.iterdir() if p.is_file()}
    for existing in list(plugin_dir.iterdir()):
        if existing.name not in src_files or existing.is_symlink() or existing.is_dir():
            if existing.is_dir() and not existing.is_symlink():
                shutil.rmtree(existing)
            else:
                existing.unlink()

    for name, src_path in src_files.items():
        dst_path = plugin_dir / name
        if dst_path.exists():
            dst_path.unlink()
        shutil.copyfile(src_path, dst_path)
        os.chmod(dst_path, 0o644)

    xml_path = configs_dir / "SSO-Auth.xml"
    provider_name = spec["providerName"]

    saml_configs_el = None
    other_oid_items = []
    canonical_links_el = None

    if xml_path.exists():
        try:
            existing_root = ET.parse(xml_path).getroot()
            existing_saml = existing_root.find("SamlConfigs")
            if existing_saml is not None:
                saml_configs_el = existing_saml
            existing_oids = existing_root.find("OidConfigs")
            if existing_oids is not None:
                for item in existing_oids.findall("item"):
                    key_str = item.findtext("key/string")
                    if key_str == provider_name:
                        existing_links = item.find("value/PluginConfiguration/CanonicalLinks")
                        if existing_links is not None and len(existing_links) > 0:
                            canonical_links_el = existing_links
                    elif key_str is not None:
                        other_oid_items.append(item)
        except ET.ParseError as err:
            print(f"jellyfin-sso-init: warning: ignoring unparseable {xml_path}: {err}", file=sys.stderr)

    root = ET.Element(
        "PluginConfiguration",
        {
            "xmlns:xsi": "http://www.w3.org/2001/XMLSchema-instance",
            "xmlns:xsd": "http://www.w3.org/2001/XMLSchema",
        },
    )
    if saml_configs_el is not None:
        root.append(saml_configs_el)
    else:
        ET.SubElement(root, "SamlConfigs")

    oid_configs_el = ET.SubElement(root, "OidConfigs")
    for item in other_oid_items:
        oid_configs_el.append(item)

    item_el = ET.SubElement(oid_configs_el, "item")
    key_el = ET.SubElement(item_el, "key")
    ET.SubElement(key_el, "string").text = provider_name
    value_el = ET.SubElement(item_el, "value")
    cfg_el = ET.SubElement(value_el, "PluginConfiguration")

    def add_text(tag: str, text: str) -> None:
        ET.SubElement(cfg_el, tag).text = text

    def add_str_list(tag: str, values: list[str]) -> None:
        arr = ET.SubElement(cfg_el, tag)
        for v in values:
            ET.SubElement(arr, "string").text = v

    add_text("OidEndpoint", spec["oidEndpoint"])
    add_text("OidClientId", spec["clientId"])
    add_text("OidSecret", secret)
    add_text("Enabled", "true")
    add_text("EnableAuthorization", "true")
    # Household-only Authelia instance: intentionally grant SSO users all-library access.
    # Revisit Roles / EnableFolderRoles before adding non-household Authelia accounts.
    add_text("EnableAllFolders", "true")
    ET.SubElement(cfg_el, "EnabledFolders")
    add_str_list("AdminRoles", spec["adminRoles"])
    add_text("PreserveAdminPermissions", "true")
    ET.SubElement(cfg_el, "Roles")
    add_text("EnableFolderRoles", "false")
    add_text("EnableLiveTvRoles", "false")
    add_text("EnableLiveTv", "false")
    add_text("EnableLiveTvManagement", "false")
    ET.SubElement(cfg_el, "LiveTvRoles")
    ET.SubElement(cfg_el, "LiveTvManagementRoles")
    ET.SubElement(cfg_el, "FolderRoleMappings")
    add_text("RoleClaim", "groups")
    add_str_list("OidScopes", spec["scopes"])
    add_text("OverrideDefaultScopes", "false")
    add_text("SchemeOverride", "https")
    add_text("NewPath", "true")
    if canonical_links_el is not None:
        cfg_el.append(canonical_links_el)
    else:
        ET.SubElement(cfg_el, "CanonicalLinks")
    add_text("DefaultUsernameClaim", "preferred_username")
    add_text("DisableHttps", "false")
    add_text("DisablePushedAuthorization", "true")
    add_text("DoNotValidateEndpoints", "false")
    add_text("DoNotValidateIssuerName", "false")
    add_text("DoNotLoadProfile", "false")

    ET.indent(root, space="  ")
    xml_bytes = ET.tostring(root, encoding="utf-8", xml_declaration=True) + b"\n"

    fd, tmp_name = tempfile.mkstemp(prefix="SSO-Auth.xml.", dir=str(tmp_dir))
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "wb") as fh:
            fh.write(xml_bytes)
        os.replace(tmp_name, xml_path)
    except BaseException:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise
  '';
in {
  options.jellyfin = {
    enable = lib.mkEnableOption "Jellyfin media server";

    port = lib.mkOption {
      type = lib.types.port;
      default = ports.jellyfin.internal;
      description = "Port for the Jellyfin web interface";
    };

    openFirewall = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to open the Jellyfin HTTP/HTTPS and discovery ports in the firewall";
    };

    user = lib.mkOption {
      type = lib.types.str;
      default = "jellyfin";
      description = "User account under which Jellyfin runs";
    };

    group = lib.mkOption {
      type = lib.types.str;
      default = "jellyfin";
      description = "Group under which Jellyfin runs";
    };

    extraGroups = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "users"
        "video"
        "render"
      ];
      description = "Additional groups for the Jellyfin service user (e.g. users for shared storage, video/render for GPU)";
    };

    dataDir = lib.mkOption {
      type = lib.types.path;
      default = "/var/lib/jellyfin";
      description = "Base data directory for Jellyfin databases, metadata, and configuration";
    };

    configDir = lib.mkOption {
      type = lib.types.path;
      default = "${cfg.dataDir}/config";
      defaultText = lib.literalExpression ''"''${config.jellyfin.dataDir}/config"'';
      description = "Directory containing Jellyfin server configuration files";
    };

    cacheDir = lib.mkOption {
      type = lib.types.path;
      default = "/var/cache/jellyfin";
      description = "Directory for Jellyfin transcodes and cache";
    };

    logDir = lib.mkOption {
      type = lib.types.path;
      default = "${cfg.dataDir}/log";
      defaultText = lib.literalExpression ''"''${config.jellyfin.dataDir}/log"'';
      description = "Directory where Jellyfin logs are stored";
    };

    mediaDir = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "Optional path to media library directory to ensure mounts are active before service starts";
    };

    hardwareAcceleration = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Whether to enable hardware acceleration for video transcoding";
      };

      type = lib.mkOption {
        type = lib.types.enum [
          "none"
          "nvenc"
          "vaapi"
          "qsv"
          "amf"
          "v4l2m2m"
          "rkmpp"
        ];
        default = "nvenc";
        description = "Hardware acceleration backend to use";
      };

      device = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Hardware acceleration device path (e.g. /dev/dri/renderD128)";
      };
    };

    package = lib.mkPackageOption pkgs "jellyfin" {};

    oidc = {
      enable = lib.mkEnableOption "OpenID Connect SSO authentication via jellyfin-plugin-sso";

      package = lib.mkOption {
        type = lib.types.package;
        default = pkgs.callPackage (lib.custom.relativeToRoot "pkgs/jellyfin-plugin-sso") {};
        defaultText = lib.literalExpression ''pkgs.callPackage (lib.custom.relativeToRoot "pkgs/jellyfin-plugin-sso") {}'';
        description = "jellyfin-plugin-sso package providing SSO-Auth plugin assemblies";
      };

      providerName = lib.mkOption {
        type = lib.types.str;
        default = "authelia";
        description = "OIDC provider identifier in jellyfin-plugin-sso";
      };

      oidEndpoint = lib.mkOption {
        type = lib.types.str;
        default = "https://${servicesCatalog.authelia.domain}";
        description = "OIDC provider base URL";
      };

      clientId = lib.mkOption {
        type = lib.types.str;
        default = "jellyfin";
        description = "OIDC client ID registered in Authelia";
      };

      clientSecretFile = lib.mkOption {
        type = with lib.types; nullOr (either path str);
        default = null;
        description = "Path to file containing plaintext OIDC client secret matching Authelia";
      };

      scopes = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = ["openid" "profile" "email" "groups"];
        description = "OIDC scopes requested from Authelia";
      };

      adminRoles = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = ["admins"];
        description = "OIDC group/role names granted Jellyfin administrator privileges";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = !cfg.oidc.enable || (cfg.oidc.clientSecretFile != null);
        message = "jellyfin.oidc.clientSecretFile must be set when jellyfin.oidc.enable is true.";
      }
    ];
    firefox.publishedBookmarks.Services = [
      {
        name = "jellyfin";
        tags = ["jellyfin" "services"];
        url = "https://${servicesCatalog.jellyfin.domain}";
      }
    ];

    services.jellyfin = {
      enable = true;
      inherit
        (cfg)
        package
        user
        group
        dataDir
        configDir
        cacheDir
        logDir
        openFirewall
        ;
      hardwareAcceleration = lib.mkIf cfg.hardwareAcceleration.enable {
        enable = true;
        inherit (cfg.hardwareAcceleration) type;
        device =
          if cfg.hardwareAcceleration.device != null
          then cfg.hardwareAcceleration.device
          else if cfg.hardwareAcceleration.type == "nvenc"
          then "/dev/dri/renderD128"
          else null;
      };
    };

    # Enable graphics drivers when hardware acceleration is enabled
    hardware.graphics.enable = lib.mkIf cfg.hardwareAcceleration.enable (lib.mkDefault true);

    # Allow access to Nvidia device nodes in systemd sandbox when using nvenc
    systemd.services.jellyfin = {
      after =
        lib.optional (config ? age) "agenix.service"
        ++ oidcDeps;
      wants =
        lib.optional (cfg.oidc.enable && (config ? age)) "agenix.service"
        ++ oidcDeps;
      restartTriggers = lib.optionals cfg.oidc.enable [cfg.oidc.package ssoInitScript];
      preStart = lib.mkBefore (
        ''
          mkdir -p "${cfg.dataDir}" "${cfg.configDir}" "${cfg.logDir}" "${cfg.cacheDir}"
        ''
        + lib.optionalString cfg.oidc.enable ''
          ${ssoInitScript}/bin/jellyfin-sso-init
        ''
      );
      serviceConfig = lib.mkIf (cfg.hardwareAcceleration.enable && cfg.hardwareAcceleration.type == "nvenc") {
        DeviceAllow = [
          "/dev/nvidiactl rw"
          "/dev/nvidia-modeset rw"
          "/dev/nvidia-uvm rw"
          "/dev/nvidia-uvm-tools rw"
          "char-nvidia-frontend rw"
          "char-nvidia-uvm rw"
          "/dev/nvidia0 rw"
        ];
      };
      unitConfig = lib.mkIf (cfg.mediaDir != null) {
        RequiresMountsFor = [cfg.mediaDir];
      };
    };

    # Add extra groups to jellyfin user
    users.users = lib.mkIf (cfg.user == "jellyfin") {
      jellyfin = {
        inherit (cfg) extraGroups;
      };
    };

    # Persist dataDir across reboots when impermanence is enabled
    impermanence.directories = lib.mkIf config.impermanence.enable [
      {
        directory = cfg.dataDir;
        user = cfg.user;
        group = cfg.group;
        mode = "0700";
      }
    ];

    systemd.tmpfiles.rules =
      [
        "d ${cfg.dataDir} 0700 ${cfg.user} ${cfg.group} -"
        "d ${cfg.configDir} 0700 ${cfg.user} ${cfg.group} -"
        "d ${cfg.cacheDir} 0700 ${cfg.user} ${cfg.group} -"
        "d ${cfg.logDir} 0700 ${cfg.user} ${cfg.group} -"
      ]
      ++ lib.optionals cfg.oidc.enable [
        "d ${cfg.dataDir}/plugins 0750 ${cfg.user} ${cfg.group} -"
        "d ${cfg.dataDir}/plugins/SSO-Auth 0750 ${cfg.user} ${cfg.group} -"
        "d ${cfg.dataDir}/plugins/configurations 0750 ${cfg.user} ${cfg.group} -"
      ]
      ++ lib.optionals config.impermanence.enable [
        "d /persist${cfg.dataDir} 0700 ${cfg.user} ${cfg.group} -"
        "d /persist${cfg.configDir} 0700 ${cfg.user} ${cfg.group} -"
        "Z /persist${cfg.dataDir} 0700 ${cfg.user} ${cfg.group} -"
      ];
  };
}
