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
    in
    lib.mkIf hasBuilders {
      nix = {
        distributedBuilds = true;
        settings.builders-use-substitutes = true;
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
        '') machines;
      };
    };
}
