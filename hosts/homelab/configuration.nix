{
  hostName,
  nodeRole ? "server",
  zigbeeNode ? false,
  k3s_init ? false,
}:
{
  lib,
  pkgs,
  config,
  modulesPath,
  ...
}:
let
  host_map = {
    homelab-01.ip = "10.42.0.4";
    homelab-02.ip = "10.42.0.5";
    homelab-03.ip = "10.42.0.6";
  };
  current_host = host_map.${hostName};
in
{
  imports = [
    (modulesPath + "/installer/scan/not-detected.nix")
    (modulesPath + "/profiles/minimal.nix")
    ../${hostName}/disk-config.nix
    ../${hostName}/hardware-configuration.nix
    (import ./services {
      inherit
        nodeRole
        zigbeeNode
        k3s_init
        hostName
        ;
    })
  ];

  # Use the systemd-boot EFI boot loader.
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;

  boot.kernelParams = [
    "i915.force_probe=46d1,i915.enable_guc=3"
    # simpledrm leaves a dangling /dev/dri/by-path/*-simple-framebuffer.0-card
    # symlink once i915 takes over, which breaks containerd device injection (jellyfin).
    "initcall_blacklist=simpledrm_platform_driver_init"
  ];
  boot.kernelPackages = pkgs.linuxPackages_latest;
  boot.kernelModules = [ "kvm-intel" ];

  # Fix for immich
  boot.kernel.sysctl = {
    "fs.inotify.max_user_instances" = 1024;
    "fs.inotify.max_user_watches" = 524288;
  };

  hardware = {
    enableAllFirmware = true;
    intel-gpu-tools.enable = true;
    graphics = {
      enable = true;
      extraPackages = with pkgs; [
        intel-media-driver
        libva-vdpau-driver
        intel-compute-runtime
        intel-ocl
        vpl-gpu-rt
      ];
    };
    cpu.intel.updateMicrocode = true;
  };

  # Set your time zone.
  time.timeZone = "Europe/Amsterdam";

  nix = {
    gc = {
      automatic = true;
      dates = "weekly";
      options = "--delete-older-than 7d";
    };
    settings = {
      experimental-features = [
        "nix-command"
        "flakes"
      ];
      auto-optimise-store = true;
    };
  };

  nixpkgs.config.allowUnfree = true;

  # Bluetooth (only relevant on the zigbee/thread node - passed through to
  # matter-server for direct Matter/Thread device commissioning, avoiding
  # Apple's iOS Thread-credential-sharing mechanism entirely).
  hardware.bluetooth = lib.mkIf zigbeeNode {
    enable = true;
    powerOnBoot = true;
  };

  # Select internationalisation properties.
  i18n.defaultLocale = "en_US.UTF-8";

  # These are for longhorn:
  services.openiscsi = {
    enable = true;
    name = "${config.networking.hostName}-initiatorhost";
  };
  systemd.services.iscsid.serviceConfig = {
    PrivateMounts = "yes";
    BindPaths = "/run/current-system/sw/bin:/bin";
  };
  systemd.tmpfiles.rules = [
    "L+ /usr/local/bin - - - - /run/current-system/sw/bin/"
  ];

  security.sudo.wheelNeedsPassword = false;

  # Define a user account.
  users.users.miro = {
    isNormalUser = true;
    extraGroups = [ "wheel" ];
    packages = with pkgs; [
      btop
    ];
    shell = pkgs.zsh;
    openssh = {
      authorizedKeys.keys = [
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINlwHFh+K51/iQw0CxgKKQPIBGUaVYVVrf6nxi5zkg7R miro@homelab"
      ];
    };
  };

  # List packages installed in system profile.
  environment.systemPackages = with pkgs; [
    # cni
    # cni-plugin-flannel
    # cni-plugins
    dig
    lsof
    # etcd
    kubectl
    neovim
    nettools
    openiscsi # needed for longhorn
    wireguard-tools # K3s Flannel
  ];

  environment.sessionVariables.LIBVA_DRIVER_NAME = "iHD";

  programs.zsh.enable = true;

  # Enable the OpenSSH daemon.
  services.openssh.enable = true;

  networking = {
    hostName = hostName;
    networkmanager = {
      enable = true;
      ensureProfiles = {
        profiles = {
          enp1s0 = {
            connection = {
              id = "enp1s0";
              type = "ethernet";
              uuid = "16864a5c-b065-38f7-9b70-263c0410fc25";
              interface-name = "enp1s0";
              autoconnect = true;
              mdns = 2;
            };
            ipv4 = {
              method = "manual";
              address1 = "${current_host.ip}/23";
              gateway = "10.42.0.1";
              dns = "127.0.0.1";
              # These routes are here so that the node can support having both:
              # - an ethernet connection
              # - and a wifi connection
              # both on different vlans and still be reachable from both
              route1 = "10.42.0.0/23,0.0.0.0";
              route1_options = "table=200";
              route2 = "0.0.0.0/0,10.42.0.1";
              route2_options = "table=200";
              # Leave the traffic to cni0 and flannel-wg alone
              routing-rule1 = "priority 998 from ${current_host.ip} to 10.44.0.0/16 table 254";
              # Respond to queries to itself on the ethernet ip
              routing-rule2 = "priority 1000 from ${current_host.ip} table 200";
              # Respond to queries to metallb services on the enthernet ip
              routing-rule3 = "priority 1001 from 10.42.1.0/24 table 200";
            };
            ipv6.method = "disabled";
          };
          wifi = {
            connection = {
              id = "wifi";
              type = "wifi";
              uuid = "07b10837-7efd-3edd-959c-2d40bc971679";
              autoconnect = true;
            };
            ipv4 = {
              method = "auto";
              never-default = true;
            };
            wifi = {
              mode = "infrastructure";
              ssid = "$WIFI_NAME";
            };
            wifi-security = {
              key-mgmt = "wpa-psk";
              psk = "$WIFI_PSK";
            };
          };
        };
        environmentFiles = [ config.secrets.homelab-shared.wifi ];
      };
    };

    nameservers = [ "127.0.0.1" ];

    firewall.enable = true;
    firewall.allowedTCPPorts = [
      22
      80
      443
      2379 # k3s: etcd
      2380 # k3s: etcd
      6443 # k3s: required so that pods can reach the API server (running on port 6443 by default)
      7946 # MetalLB
      9100 # Node Exporter
      10250 # k3s: Kubelet metrics
    ];

    firewall.allowedUDPPorts = [
      7946 # MetalLB
      51820 # Wireguard for Flannel K3s
    ];
  };

  system.stateVersion = "25.05";
}
