# Copyright (c) Joel Benway
# SPDX-License-Identifier: MIT
{
  config,
  lib,
  pkgs,
  inputs,
  ...
}: let
  cfg = config.llm;
  ports = import (lib.custom.relativeToRoot "data/ports.nix");
  modelsCatalog = import (lib.custom.relativeToRoot "data/models.nix");

  formatIniValue = v:
    if builtins.isBool v
    then
      (
        if v
        then "true"
        else "false"
      )
    else toString v;

  renderIniSection = name: attrs: let
    lines = lib.mapAttrsToList (k: v: "${k} = ${formatIniValue v}") attrs;
  in ''
    [${name}]
    ${lib.concatStringsSep "\n" lines}
  '';

  globalPresetAttrs =
    modelsCatalog.defaults
    // {
      threads = cfg.threads;
    }
    // lib.optionalAttrs (cfg.numa != null) {
      numa = cfg.numa;
    };

  modelPresetSections =
    lib.mapAttrsToList (id: m:
      renderIniSection id (
        {
          hf-repo = m.hfRepo;
          ctx-size = m.context;
        }
        // (m.llama or {})
      ))
    modelsCatalog.models;

  modelsPresetFile = pkgs.writeText "llama-models.ini" ''
    version = 1

    ${renderIniSection "*" globalPresetAttrs}
    ${lib.concatStringsSep "\n" modelPresetSections}
  '';

  # Declarative metadata consumed by gguf-cache-gc to identify declared vs orphan repos/tags
  declaredModelsJson = pkgs.writeText "llama-declared-models.json" (
    builtins.toJSON (
      lib.mapAttrsToList (id: m: let
        parts = lib.splitString ":" m.hfRepo;
        repo = builtins.elemAt parts 0;
        tag =
          if builtins.length parts > 1
          then builtins.elemAt parts 1
          else "";
      in {
        inherit id repo tag;
        folderName = "models--${lib.replaceStrings ["/"] ["--"] repo}";
        hfRepo = m.hfRepo;
        pin = m.pin or false;
      })
      modelsCatalog.models
    )
  );

  cacheGcPackage = inputs.gguf-cache-gc.packages.${pkgs.stdenv.hostPlatform.system}.default;

  llmCacheGcWrapper = pkgs.writeShellScriptBin "llm-cache-gc" ''
    exec ${cacheGcPackage}/bin/gguf-cache-gc \
      --cache-dir ${lib.escapeShellArg (toString cfg.cacheDir)} \
      --manifest ${lib.escapeShellArg (toString declaredModelsJson)} \
      --max-age-days ${lib.escapeShellArg (toString cfg.cacheGc.maxAgeDays)} \
      --max-size-gb ${lib.escapeShellArg (toString cfg.cacheGc.maxSizeGB)} \
      "$@"
  '';
in {
  options.llm = {
    enable = lib.mkEnableOption "Local LLM inference server (llama.cpp Router Mode)";

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.llama-cpp-vulkan;
      defaultText = lib.literalExpression "pkgs.llama-cpp-vulkan";
      description = "llama-cpp package to run (e.g., pkgs.llama-cpp-vulkan or pkgs.llama-cpp).";
    };

    host = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1";
      description = "Listen address for llama-server.";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = ports.llm.internal;
      description = "Listen port for llama-server.";
    };

    threads = lib.mkOption {
      type = lib.types.int;
      default = 8;
      description = "Physical CPU core count for llama-server (avoid hyperthreads on dual-socket Xeon).";
    };

    numa = lib.mkOption {
      type = lib.types.nullOr (lib.types.enum ["distribute" "isolate" "numactl"]);
      default = null;
      description = "NUMA strategy for multi-socket systems (e.g., 'distribute' on dual-socket Xeon).";
    };

    modelsMax = lib.mkOption {
      type = lib.types.int;
      default = 1;
      description = "Maximum models loaded concurrently in Router Mode before LRU eviction.";
    };

    sleepIdleSeconds = lib.mkOption {
      type = lib.types.int;
      default = 600;
      description = "Unload idle models from RAM/VRAM after this many seconds of inactivity.";
    };

    cacheDir = lib.mkOption {
      type = lib.types.path;
      default = "/var/cache/llama-cpp";
      description = "Persistent directory for LLAMA_CACHE (downloaded GGUF weights and manifests).";
    };

    gpuAccess = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Grant the llama-cpp service access to GPU device nodes (Vulkan/DRM/NVIDIA).";
    };

    cacheGc = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Enable periodic garbage collection of stale, removed, or over-budget GGUF cache files.";
      };

      maxAgeDays = lib.mkOption {
        type = lib.types.int;
        default = 30;
        description = "Positive day threshold (> 0) for evicting unpinned models untouched for longer than this many days.";
      };

      maxSizeGB = lib.mkOption {
        type = lib.types.int;
        default = 45;
        description = "Positive soft size budget (> 0 GiB) for LLAMA_CACHE; oldest-used unpinned models are evicted LRU above this.";
      };

      dates = lib.mkOption {
        type = lib.types.str;
        default = "Sun *-*-* 04:30:00";
        description = "Systemd OnCalendar schedule for gguf-cache-gc.timer.";
      };
    };
  };

  imports = [inputs.gguf-cache-gc.nixosModules.default];

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.cacheGc.maxAgeDays > 0;
        message = "llm.cacheGc.maxAgeDays must be > 0 (got ${toString cfg.cacheGc.maxAgeDays}); gguf-cache-gc treats 0 as disabling age eviction rather than an immediate threshold.";
      }
      {
        assertion = cfg.cacheGc.maxSizeGB > 0;
        message = "llm.cacheGc.maxSizeGB must be > 0 (got ${toString cfg.cacheGc.maxSizeGB}); gguf-cache-gc treats 0 as an unlimited cache budget rather than a 0 GiB limit.";
      }
    ];

    environment.systemPackages = [
      cfg.package
      llmCacheGcWrapper
    ];

    users.users.llama-cpp = {
      isSystemUser = true;
      group = "llama-cpp";
      extraGroups = lib.optionals cfg.gpuAccess [
        "video"
        "render"
      ];
      description = "llama.cpp Router Mode service user";
    };

    users.groups.llama-cpp = {};

    services.llama-cpp = {
      enable = true;
      package = cfg.package;
      openFirewall = false;
      settings = {
        host = cfg.host;
        port = cfg.port;
        models-max = cfg.modelsMax;
        sleep-idle-seconds = cfg.sleepIdleSeconds;
        models-preset = modelsPresetFile;
      };
    };

    # Create cacheDir strictly after its backing mount (e.g., nofail /mnt/cache SSD)
    # is ready, avoiding systemd-tmpfiles-setup creating it on rootfs underneath the mount.
    systemd.services.llama-cpp-cache-init = {
      description = "Ensure persistent llama.cpp cache directory exists on mounted storage";
      unitConfig.RequiresMountsFor = [cfg.cacheDir];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${pkgs.coreutils}/bin/install -d -m 0750 -o llama-cpp -g llama-cpp ${lib.escapeShellArg cfg.cacheDir}";
      };
    };

    systemd.services.llama-cpp = {
      after = ["llama-cpp-cache-init.service"];
      requires = ["llama-cpp-cache-init.service"];
      unitConfig.RequiresMountsFor = [cfg.cacheDir];
      serviceConfig =
        {
          DynamicUser = lib.mkForce false;
          User = "llama-cpp";
          Group = "llama-cpp";
          SupplementaryGroups = lib.optionals cfg.gpuAccess [
            "video"
            "render"
          ];
          Environment = lib.mkForce [
            "LLAMA_CACHE=${cfg.cacheDir}"
          ];
          ReadWritePaths = [cfg.cacheDir];
          PrivateUsers = lib.mkForce (!cfg.gpuAccess);
          # Vulkan/NVIDIA shader compilation requires JIT executable mappings
          MemoryDenyWriteExecute = lib.mkForce (!cfg.gpuAccess);
        }
        // lib.optionalAttrs cfg.gpuAccess {
          DeviceAllow = [
            "/dev/dri rw"
            "char-drm rw"
            "/dev/nvidiactl rw"
            "/dev/nvidia-modeset rw"
            "/dev/nvidia-uvm rw"
            "/dev/nvidia-uvm-tools rw"
            "char-nvidia-frontend rw"
            "char-nvidia-uvm rw"
            "/dev/nvidia0 rw"
          ];
        };
    };

    # gguf-cache-gc garbage collector (via imported module)
    services.gguf-cache-gc = lib.mkIf cfg.cacheGc.enable {
      enable = true;
      package = cacheGcPackage;
      cacheDir = cfg.cacheDir;
      createCacheDir = false;
      manifest = declaredModelsJson;
      maxAgeDays = cfg.cacheGc.maxAgeDays;
      maxSizeGB = cfg.cacheGc.maxSizeGB;
      dates = cfg.cacheGc.dates;
      user = "llama-cpp";
      group = "llama-cpp";
    };

    # Order gguf-cache-gc after llama-cpp-cache-init (which creates cacheDir on mounted storage)
    systemd.services.gguf-cache-gc = lib.mkIf cfg.cacheGc.enable {
      after = ["llama-cpp-cache-init.service"];
      requires = ["llama-cpp-cache-init.service"];
    };
  };
}
