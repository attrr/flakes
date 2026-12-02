{
  ctx.nixos =
    {
      ctx,
      lib,
      ...
    }:
    let
      machines = ctx.nix.build-machines;
      hasBuilders = machines != [ ];
      substituters = builtins.filter (b: (b.cachePublicKey or "") != "") machines;
      signingKey = ctx.services.nix-builder.signing-key;
      hasCacheKey = ctx.services.nix-builder.enable && signingKey != null;
    in
    lib.mkMerge [
      (lib.mkIf hasCacheKey {
        nix.settings.secret-key-files = [ signingKey.path ];
        infra.secrets = [
          {
            path = signingKey.path;
            restartUnits = [ "nix-daemon.service" ];
          }
        ];
      })

      (lib.mkIf hasBuilders {
        nix = {
          distributedBuilds = true;
          settings = {
            builders-use-substitutes = true;
          }
          // lib.optionalAttrs (substituters != [ ]) {
            # Keep local fallback (including QEMU binfmt) working when a remote ssh-ng substituter is offline.
            fallback = lib.mkDefault true;
            extra-substituters = map (
              b: "ssh-ng://nix-ssh@${b.hostName}?ssh-key=${b.sshKey.path}&priority=50"
            ) substituters;
            extra-trusted-public-keys = map (b: b.cachePublicKey) substituters;
          };
          buildMachines = map (b: {
            inherit (b) hostName systems maxJobs;
            protocol = "ssh-ng";
            sshUser = "nix-ssh";
            sshKey = b.sshKey.path;
            speedFactor = 2;
            supportedFeatures = b.features;
          }) machines;
        };

        programs.ssh = {
          knownHosts = lib.listToAttrs (
            map (b: {
              name = b.hostName;
              value = {
                hostNames = [
                  (if b.port == 22 then b.hostName else "[${b.hostName}]:${toString b.port}")
                ];
                publicKey = b.publicHostKey;
              };
            }) (builtins.filter (b: b.publicHostKey != "") machines)
          );
          extraConfig = lib.concatMapStringsSep "\n" (b: ''
            Match host ${b.hostName} user nix-ssh
              Port ${toString b.port}
              ConnectTimeout 5
          '') machines;
        };
      })
    ];
}
