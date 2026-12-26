{
  homeManager =
    { config, lib, ... }:
    let
      cfg = config.programs.ssh;
    in
    {
      options.programs.ssh = {
        defaultAgent = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = "Default IdentityAgent socket path for managed agent-backed identities.";
        };

        identities = lib.mkOption {
          type = lib.types.attrsOf (
            lib.types.submodule (
              { name, config, ... }:
              {
                options = {
                  files = lib.mkOption {
                    type = lib.types.listOf lib.types.str;
                    default = [ ];
                    description = "Explicit IdentityFile paths (overrides publicKeys when non-empty).";
                  };
                  publicKeys = lib.mkOption {
                    type = lib.types.attrsOf lib.types.str;
                    default = { };
                    description = "Named public keys (`label -> pubkey`) materialized under ~/.ssh/keyrings/managed/<identity>/<label>.pub.";
                  };
                  resolvedFiles = lib.mkOption {
                    type = lib.types.listOf lib.types.str;
                    readOnly = true;
                    description = "Effective IdentityFile paths (files if non-empty, otherwise managed .pub paths).";
                  };
                  agent = lib.mkOption {
                    type = lib.types.nullOr lib.types.str;
                    default = null;
                    description = "IdentityAgent socket path (or \"none\") for this identity.";
                  };
                  identitiesOnly = lib.mkOption {
                    type = lib.types.bool;
                    default = true;
                  };
                };

                config.resolvedFiles =
                  if config.files != [ ] then
                    config.files
                  else
                    map (label: "~/.ssh/keyrings/managed/${name}/${label}.pub") (builtins.attrNames config.publicKeys);
              }
            )
          );
          default = { };
          description = "Logical identity table mapping cluster groups and named keys to client { files/publicKeys, agent }.";
        };

        knownHosts = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          description = "Declarative known_hosts lines written to knownHostsFile.";
        };

        knownHostsFile = lib.mkOption {
          type = lib.types.str;
          default = ".ssh/known_hosts.d/cluster";
          description = "Relative path under $HOME for managed known_hosts.";
        };
      };

      config = lib.mkIf cfg.enable {
        programs.ssh.enableDefaultConfig = lib.mkDefault false;

        home.file =
          lib.optionalAttrs (cfg.knownHosts != [ ]) {
            ${cfg.knownHostsFile}.text = lib.concatStringsSep "\n" cfg.knownHosts + "\n";
          }
          // lib.concatMapAttrs (
            name: id:
            lib.optionalAttrs (id.files == [ ]) (
              lib.mapAttrs' (
                label: pub:
                lib.nameValuePair ".ssh/keyrings/managed/${name}/${label}.pub" {
                  text = lib.trim pub + "\n";
                }
              ) id.publicKeys
            )
          ) cfg.identities;
      };
    };

  ctx =
    {
      config,
      lib,
      ctx,
      registry,
      ...
    }:
    let
      cfg = config.programs.ssh;
      clusterHosts = registry.ssh.hosts or { };
      knownHostsPath = "~/${cfg.knownHostsFile}";
      isSecretRef = v: lib.isAttrs v && (v._type or "") == "secret-ref";

      resolveIdentity =
        {
          identity ? null,
          identity-file ? null,
          identity-agent ? null,
        }:
        let
          preset = if identity != null then (cfg.identities.${identity} or null) else null;
          files =
            if isSecretRef identity-file then
              lib.optional (
                config.secrets.enable && (config.infra.secretPaths ? ${identity-file.name})
              ) config.infra.secretPaths.${identity-file.name}
            else if identity-file != null then
              [ identity-file ]
            else if preset != null then
              preset.resolvedFiles
            else
              [ ];
          agent =
            if identity-agent != null then
              identity-agent
            else if isSecretRef identity-file then
              "none"
            else if preset != null then
              if preset.agent != null then preset.agent else cfg.defaultAgent
            else
              null;
          identitiesOnly = if preset != null then preset.identitiesOnly else files != [ ];
        in
        lib.optionalAttrs (files != [ ] || agent != null) { IdentitiesOnly = identitiesOnly; }
        // lib.optionalAttrs (files != [ ]) {
          IdentityFile = if builtins.length files == 1 then builtins.head files else files;
        }
        // lib.optionalAttrs (agent != null) { IdentityAgent = agent; };

      mkClusterBlocks =
        name: h:
        let
          pattern = "${name}*";
          isIpv6Only = lib.elem "ipv6-only" h.tags;
          # ipv6-only hosts default to fqdn (tailscale/DNS); `<host>.*` connects direct via public IPv6
          primaryAddr = if isIpv6Only || h.address == null then h.fqdn else h.address;
        in
        {
          ${pattern} = lib.mkDefault (
            {
              HostName = primaryAddr;
              User = h.user;
            }
            // lib.optionalAttrs (h.external-port != 22) { Port = h.external-port; }
            // resolveIdentity { identity = h.group; }
            // lib.optionalAttrs (lib.elem "drifting" h.tags) { UserKnownHostsFile = knownHostsPath; }
          );
        }
        // lib.optionalAttrs (isIpv6Only && h.ipv6-public != [ ]) {
          "${name}.*" = lib.mkDefault (
            lib.hm.dag.entryBefore [ pattern ] {
              HostName = if h.address != null then h.address else builtins.head h.ipv6-public;
            }
          );
        }
        // lib.mapAttrs' (
          label: addr:
          lib.nameValuePair "${name}+${label}" (
            lib.mkDefault (lib.hm.dag.entryBefore [ pattern ] { HostName = addr; })
          )
        ) h.extra-addresses;

      forgejoBlock =
        lib.optionalAttrs
          ((registry.forgejo.domain or null) != null && (registry.forgejo.sshPort or null) != null)
          {
            ${registry.forgejo.domain} = lib.mkDefault (
              { Port = registry.forgejo.sshPort; } // resolveIdentity { identity = "git"; }
            );
          };

      extraBlocks = lib.mapAttrs (
        _: e:
        lib.mkDefault (
          lib.optionalAttrs (e.address != null) { HostName = e.address; }
          // lib.optionalAttrs (e.user != null) { User = e.user; }
          // lib.optionalAttrs (e.port != null && e.port != 22) { Port = e.port; }
          // lib.optionalAttrs (e.proxy != null) { ProxyCommand = "connect-proxy -S ${e.proxy} %h %p"; }
          // lib.optionalAttrs (e.proxy-jump != null) { ProxyJump = e.proxy-jump; }
          // resolveIdentity { inherit (e) identity identity-file identity-agent; }
          // e.extra-options
        )
      ) ctx.ssh.extra;

      formatToken = addr: port: if port == 22 then addr else "[${addr}]:${toString port}";
      knownLines =
        pub: tokens:
        let
          parts = lib.splitString " " pub;
        in
        lib.optionals (pub != null && builtins.length parts >= 2) (
          map (tok: "${tok} ${builtins.elemAt parts 0} ${builtins.elemAt parts 1}") tokens
        );

      clusterKnownHosts = lib.concatLists (
        lib.mapAttrsToList (
          _: h:
          let
            addrs = lib.unique (
              lib.filter (x: x != null && x != "") (
                [
                  h.address
                  h.fqdn
                ]
                ++ h.ipv4-public
                ++ h.ipv6-public
                ++ lib.attrValues h.extra-addresses
              )
            );
          in
          knownLines h.host-key-pub (map (a: formatToken a h.external-port) addrs)
        ) clusterHosts
      );

      extraKnownHosts = lib.concatLists (
        lib.mapAttrsToList (
          _: e:
          lib.optionals (e.address != null && e.host-key-pub != null) (
            knownLines e.host-key-pub [ (formatToken e.address (if e.port != null then e.port else 22)) ]
          )
        ) ctx.ssh.extra
      );

      secretIncludes = map (s: s.name) ctx.ssh.secret-includes;
      secretIdentityFiles = lib.concatMap (
        e: lib.optional (isSecretRef e.identity-file) e.identity-file.name
      ) (lib.attrValues ctx.ssh.extra);
    in
    lib.mkIf cfg.enable {
      infra.secrets = map (name: {
        inherit name;
        mode = "0400";
      }) (lib.unique (secretIncludes ++ secretIdentityFiles));

      programs.ssh = {
        identities = lib.mapAttrs (_: keys: {
          publicKeys = lib.mapAttrs (_: lib.mkDefault) keys;
        }) (ctx.ssh.public-keys or { });
        knownHosts = clusterKnownHosts ++ extraKnownHosts ++ ctx.ssh.extra-known-hosts;
        includes = lib.optionals config.secrets.enable (
          lib.concatMap (
            name: lib.optional (config.infra.secretPaths ? ${name}) config.infra.secretPaths.${name}
          ) secretIncludes
        );
        settings =
          lib.foldl' (acc: b: acc // b) { } (lib.mapAttrsToList mkClusterBlocks clusterHosts)
          // forgejoBlock
          // extraBlocks;
      };
    };
}
