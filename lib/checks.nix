{
  self,
  inputs,
  nixpkgs,
  disko,
  deploy-rs,
  finix,
  treefmt-nix,
}:
system:
let
  inherit (nixpkgs) lib;
  pkgs = nixpkgs.legacyPackages.${system};
  aspectLib = import ./aspects.nix { inherit lib; };

  nixSrc = lib.fileset.toSource {
    root = ../.;
    fileset = lib.fileset.difference (lib.fileset.fileFilter (f: f.hasExt "nix") ../.) ../ctx;
  };

  driftingSrc = lib.fileset.toSource {
    root = ./drifting;
    fileset = lib.fileset.unions [
      ./drifting/pyproject.toml
      ./drifting/src
      ./drifting/tests
    ];
  };

  driftingPyEnv = pkgs.python3.withPackages (ps: [
    ps.click
    ps.pytest
  ]);

  pureNixos = lib.nixosSystem {
    inherit system;
    modules = [
      self.nixosModules.default
      disko.nixosModules.disko
      {
        system.stateVersion = lib.trivial.release;
        fileSystems."/" = {
          device = "/dev/null";
          fsType = "ext4";
        };
        boot.loader.grub.enable = false;
      }
    ];
  };

  nixosContainerModules = [
    inputs.sops-nix.nixosModules.sops
  ]
  ++ aspectLib.resolveModule "nixos" [ ../modules/profiles/container ];

  nixosContainer = pureNixos.extendModules {
    modules = nixosContainerModules;
  };

  nixosContainerPodman = pureNixos.extendModules {
    modules = nixosContainerModules ++ [
      {
        infra.container.runtime = "podman";
        services.resolved.enable = true;
        services.endlessh.enable = true;
      }
    ];
  };

  nixosContainerOpenvz = pureNixos.extendModules {
    modules = nixosContainerModules ++ [
      { infra.container.runtime = "openvz"; }
    ];
  };

  pureHm = inputs.home-manager.lib.homeManagerConfiguration {
    inherit pkgs;
    modules = [
      self.homeModules.default
      {
        home.username = "check";
        home.homeDirectory = "/home/check";
        home.stateVersion = lib.trivial.release;
        programs.ssh.enable = true;
      }
    ];
  };

  finixContainerOpenvz = lib.evalModules {
    specialArgs = {
      inherit inputs self finix;
      modules = finix.nixosModules;
    };
    modules = [
      self.finixModules.default
    ]
    ++ aspectLib.resolveModule "finix" [ ../modules/profiles/container ]
    ++ [
      {
        nixpkgs.hostPlatform = system;
        nixpkgs.overlays = [ self.overlays.default ];
        networking.hostName = "openvz-check";
        infra.container.runtime = "openvz";
        infra.network = {
          topology = "static";
          ipv4.addresses = [ "10.0.0.2/24" ];
        };
      }
    ];
  };
in
lib.optionalAttrs (builtins.pathExists ../ctx/flake.nix) (
  deploy-rs.lib.${system}.deployChecks self.deploy
)
// {
  format = (treefmt-nix.lib.evalModule pkgs ./treefmt.nix).config.build.check self;

  deadnix = pkgs.runCommand "check-deadnix" { nativeBuildInputs = [ pkgs.deadnix ]; } ''
    deadnix --fail --no-lambda-pattern-names ${nixSrc}
    touch $out
  '';

  drifting-ruff = pkgs.runCommand "check-drifting-ruff" { nativeBuildInputs = [ pkgs.ruff ]; } ''
    ruff check --config ${driftingSrc}/pyproject.toml ${driftingSrc}/src ${driftingSrc}/tests
    touch $out
  '';

  drifting-pyright =
    pkgs.runCommand "check-drifting-pyright" { nativeBuildInputs = [ pkgs.pyright ]; }
      ''
        pyright --project ${driftingSrc}/pyproject.toml --pythonpath ${driftingPyEnv}/bin/python
        touch $out
      '';

  drifting-pytest = pkgs.runCommand "check-drifting-pytest" { } ''
    PYTHONPATH=${driftingSrc}/src ${driftingPyEnv}/bin/pytest -q -p no:cacheprovider ${driftingSrc}/tests
    touch $out
  '';

  pure-nixos-modules =
    assert builtins.isString pureNixos.config.system.build.toplevel.drvPath;
    pkgs.runCommand "check-pure-nixos-modules" { } ''
      touch $out
    '';

  pure-hm-modules =
    assert builtins.isString pureHm.activationPackage.drvPath;
    pkgs.runCommand "check-pure-hm-modules" { } ''
      touch $out
    '';

  nixos-container-profile =
    assert nixosContainer.config.infra.container.runtime == "lxc";
    assert builtins.isString nixosContainer.config.system.activationScripts.containerLustrate;
    assert !nixosContainerPodman.config.services.resolved.enable;
    assert !nixosContainerPodman.config.networking.nftables.enable;
    assert
      nixosContainerPodman.config.services.endlessh.enable
      ->
        !nixosContainerPodman.config.systemd.services.endlessh.serviceConfig.DynamicUser
        && nixosContainerPodman.config.systemd.services.endlessh.serviceConfig.RootDirectory == "";
    assert builtins.isString nixosContainerPodman.config.system.build.toplevel.drvPath;
    assert lib.any (a: !a.assertion) nixosContainerOpenvz.config.assertions;
    pkgs.runCommand "check-nixos-container-profile" { } ''
      touch $out
    '';

  finix-container-openvz =
    let
      cfg = finixContainerOpenvz.config;
    in
    assert cfg.infra.finix.legacyInotify;
    assert !cfg.services.nftables.enable;
    assert cfg.providers.firewall.backend == "none";
    assert cfg.infra.network.interface == "venet0";
    assert (cfg.programs.ifupdown-ng.iface.venet0.up or [ ]) != [ ];
    assert cfg.finit.run.vzfifo.enable;
    assert
      cfg.infra.container.bashWrapper != null && cfg.infra.container.bashWrapper.name == "openvz-bash";
    assert builtins.isString cfg.system.topLevel.drvPath;
    pkgs.runCommand "check-finix-container-openvz" { } ''
      touch $out
    '';
}
