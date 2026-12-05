# Copyright (c) Joel Benway
# SPDX-License-Identifier: MIT
{pkgs, ...}: {
  services = {
    printing.enable = true;
    avahi = {
      enable = true;
      nssmdns4 = true;
      openFirewall = true;
    }; # avahi
  }; # services

  hardware = {
    printers = {
      ensureDefaultPrinter = "Brother_MFC_J1010DW";
      ensurePrinters = [
        {
          name = "Brother_MFC_J1010DW";
          description = "Brother MFC-J1010DW";
          location = "Home (IoT VLAN)";
          deviceUri = "ipp://printer.iot.home/ipp/print";
          model = "drv:///cupsfilters.drv/pwgrast.ppd";
        }
      ];
    }; # printers

    sane = {
      enable = true;
      extraBackends = [pkgs.sane-airscan];
    }; # sane
  }; # hardware

  environment.etc."sane.d/airscan.conf".text = ''
    [devices]
    "Brother MFC-J1010DW" = http://printer.iot.home/eSCL
  '';
}
