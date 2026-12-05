# Hardware configuration for gamebox (physical PC).
#
# ASUS ROG Maximus IX Hero (Z270), Intel i7-7700K, 16 GiB DDR4,
# Samsung 960 Pro NVMe, GTX 1080 Ti (Pascal), Intel I219-V Ethernet
# (enp0s31f6), Intel AX210 Wi-Fi (wlp3s0).
{ config, lib, pkgs, modulesPath, ... }:
{
  imports = [ (modulesPath + "/installer/scan/not-detected.nix") ];

  boot.loader.systemd-boot.enable = true;
  boot.loader.systemd-boot.configurationLimit = 10;
  # Memtest86+ in the boot menu, for validating RAM after an XMP change or a
  # platform swap. One-shot boot into it with
  #   sudo systemctl reboot --boot-loader-entry=memtest86.conf
  # ONLY with a person and a monitor at the box: Memtest86+ loops until reset,
  # so gamebox (the primary CI pool) stays offline until someone reboots it,
  # and results show only on a real monitor (the box runs on an HDMI dummy plug).
  # See docs/plans/2026-11-30-gamebox-cpu-upgrade.md.
  boot.loader.systemd-boot.memtest86.enable = true;
  # Physical UEFI machine: let NixOS register its own boot entry.
  boot.loader.efi.canTouchEfiVariables = true;

  boot.initrd.availableKernelModules = [ "xhci_pci" "ahci" "nvme" "usbhid" "usb_storage" "sd_mod" ];
  boot.kernelModules = [ "kvm-intel" ];

  # iwlwifi (AX210) firmware lives in linux-firmware; without this the Wi-Fi
  # card is dead on first boot and the box is unreachable at the office.
  hardware.enableRedistributableFirmware = true;
  hardware.cpu.intel.updateMicrocode = true;

  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";

  # Swap partition (disko.nix) is primary; zram absorbs short spikes first.
  zramSwap = {
    enable = true;
    memoryPercent = 50;
  };
}
