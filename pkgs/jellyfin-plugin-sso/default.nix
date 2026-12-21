# Copyright (c) Joel Benway
# SPDX-License-Identifier: MIT
{
  lib,
  stdenvNoCC,
  fetchurl,
  unzip,
}:
stdenvNoCC.mkDerivation (finalAttrs: {
  pname = "jellyfin-plugin-sso";
  version = "5.1.1";

  src = fetchurl {
    url = "https://github.com/K0lin/jellyfin-plugin-sso/releases/download/v${finalAttrs.version}/sso-authentication_${finalAttrs.version}.zip";
    hash = "sha256-2xJrR2O9o6N1T6IQMjL8A+8b+SnP7aNfLprznIdSM7E=";
  };

  dontUnpack = true;

  nativeBuildInputs = [unzip];

  installPhase = ''
    runHook preInstall
    mkdir -p "$out/share/jellyfin-plugin-sso"
    unzip -q "$src" -d "$out/share/jellyfin-plugin-sso"
    chmod 0644 "$out/share/jellyfin-plugin-sso/"*
    runHook postInstall
  '';

  meta = {
    description = "SSO Authentication plugin for Jellyfin (K0lin fork for Jellyfin 12+)";
    homepage = "https://github.com/K0lin/jellyfin-plugin-sso";
    license = lib.licenses.gpl3Only;
    platforms = lib.platforms.all;
  };
})
