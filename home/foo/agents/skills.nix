{
  lib,
  pkgs,
  config,
  ...
}:
let
  inherit (lib) mkOption types;
  cfg = config.agents;

  # Wrap every bin of `package` with default env and extra PATH entries.
  wrapPackage =
    name:
    {
      package,
      env,
      path,
    }:
    if env == { } && path == [ ] then
      package
    else
      pkgs.symlinkJoin {
        name = "${name}-wrapped-${package.version or "0"}";
        paths = [ package ];
        nativeBuildInputs = [ pkgs.makeWrapper ];
        postBuild = ''
          for bin in "$out"/bin/*; do
            [ -e "$bin" ] || continue
            wrapProgram "$bin" ${
              lib.escapeShellArgs (
                lib.concatLists (
                  lib.mapAttrsToList (k: v: [
                    "--set-default"
                    k
                    (toString v)
                  ]) env
                )
                ++ lib.optionals (path != [ ]) [
                  "--prefix"
                  "PATH"
                  ":"
                  (lib.makeBinPath path)
                ]
              )
            }
          done
        '';
        meta = package.meta or { };
      };

  # Harnesses with a home-manager module get skills via programs.<module>.skills
  # (only applied when that module is enabled); the rest are linked by hand.
  hmTargets = {
    claude = "claude-code";
    opencode = "opencode";
    codex = "codex";
    agy = "antigravity-cli";
  };
  fileTargets = {
    pi = ".pi/agent/skills";
  };

  # `targets = null` links into agents.defaultSkillDirs; otherwise into the
  # listed harnesses' own skill directories.
  mkSkillType =
    sourceType: description:
    types.coercedTo sourceType (source: { inherit source; }) (
      types.submodule {
        options = {
          source = mkOption {
            type = sourceType;
            inherit description;
          };
          targets = mkOption {
            type = types.nullOr (types.listOf (types.enum (lib.attrNames (hmTargets // fileTargets))));
            default = null;
            description = "Target harnesses; null uses agents.defaultSkillDirs.";
          };
        };
      }
    );

  toolType = types.submodule (
    { name, config, ... }:
    {
      options = {
        package = mkOption {
          type = types.package;
          description = "CLI package; installed (wrapped with env/path) into home.packages.";
        };

        env = mkOption {
          type = types.attrsOf (types.either types.str types.path);
          default = { };
          description = "Default environment variables (--set-default) for the package's binaries.";
        };

        path = mkOption {
          type = types.listOf types.package;
          default = [ ];
          description = "Packages prepended to PATH for the package's binaries.";
        };

        skills = mkOption {
          type = types.attrsOf (
            mkSkillType types.str "Skill directory, relative to `package` (or absolute)."
          );
          default = { };
          description = "Skills shipped by the package, merged into agents.skills.";
        };

        mcp = mkOption {
          type = types.attrsOf (
            types.submodule {
              freeformType = types.attrsOf types.anything;
              options.command = mkOption {
                type = types.str;
                default = lib.getExe config.finalPackage;
                defaultText = lib.literalExpression "lib.getExe finalPackage";
              };
            }
          );
          default = { };
          description = "MCP servers provided by the package, merged into programs.mcp.servers.";
        };

        finalPackage = mkOption {
          type = types.package;
          readOnly = true;
          default = wrapPackage name { inherit (config) package env path; };
          description = "The wrapped package.";
        };
      };
    }
  );

  localDir = ./skills;
  localSkills = lib.optionalAttrs (builtins.pathExists localDir) (
    lib.mapAttrs (name: _: localDir + "/${name}") (
      lib.filterAttrs (_: type: type == "directory") (builtins.readDir localDir)
    )
  );

  toolSkills = lib.concatMapAttrs (
    _: tool:
    lib.mapAttrs (_: skill: {
      inherit (skill) targets;
      source = if lib.hasPrefix "/" skill.source then skill.source else "${tool.package}/${skill.source}";
    }) tool.skills
  ) cfg.tools;

  toolMcpServers = lib.concatMapAttrs (_: tool: tool.mcp) cfg.tools;

  skillsFor =
    target:
    lib.mapAttrs (_: skill: skill.source) (
      lib.filterAttrs (_: skill: skill.targets != null && lib.elem target skill.targets) cfg.skills
    );

  hmSkills = lib.filterAttrs (_: skills: skills != { }) (
    lib.mapAttrs (target: _: skillsFor target) hmTargets
  );
in
{
  options.agents = {
    defaultSkillDirs = mkOption {
      type = types.listOf types.str;
      default = [
        ".agents/skills" # pi, codex, opencode
        ".claude/skills" # claude
        ".gemini/config/skills" # agy (cli + hub)
      ];
      description = "Shared directories used when a skill omits targets.";
    };

    skills = mkOption {
      type = types.attrsOf (mkSkillType types.path "Skill directory containing SKILL.md.");
      default = { };
      description = "Standalone agent skills, as a path or { source; targets; }.";
    };

    tools = mkOption {
      type = types.attrsOf toolType;
      default = { };
      description = "CLI packages for agents, with their optional skills and MCP servers.";
    };
  };

  config = {
    assertions = lib.mapAttrsToList (target: _: {
      assertion = config.programs.${hmTargets.${target}}.enable;
      message = "agents.skills targets `${target}`, but programs.${hmTargets.${target}} is not enabled.";
    }) hmSkills;

    agents.skills = lib.mkMerge [
      localSkills
      toolSkills
    ];

    home.packages = lib.mapAttrsToList (_: tool: tool.finalPackage) cfg.tools;

    programs =
      lib.mapAttrs' (
        target: module:
        lib.nameValuePair module (lib.mkIf (hmSkills ? ${target}) { skills = hmSkills.${target}; })
      ) hmTargets
      // {
        mcp = lib.mkIf (toolMcpServers != { }) {
          enable = true;
          servers = toolMcpServers;
        };
      };

    home.file =
      # targets = null: shared directories
      lib.concatMapAttrs (
        name: skill:
        lib.optionalAttrs (skill.targets == null) (
          lib.genAttrs (map (dir: "${dir}/${name}") cfg.defaultSkillDirs) (_: {
            inherit (skill) source;
          })
        )
      ) cfg.skills
      # harnesses without a home-manager module
      // lib.concatMapAttrs (
        target: dir:
        lib.mapAttrs' (name: source: lib.nameValuePair "${dir}/${name}" { inherit source; }) (
          skillsFor target
        )
      ) fileTargets;
  };
}
