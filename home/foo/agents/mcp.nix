{
  lib,
  pkgs,
  config,
  ...
}:
let
  mcpServers = config.programs.mcp.servers;

  # pi has no programs.pi module; render programs.mcp.servers for it ourselves.
  piMcpServers = lib.mapAttrs (
    name: server:
    lib.hm.mcp.transformMcpServer {
      inherit server;
      extraTransforms = [ (lib.hm.mcp.wrapEnvFilesCommand { inherit pkgs name; }) ];
    }
  ) mcpServers;

  # opencode and codex mix MCP with user-writable state in a single file, so we
  # merge MCP entries into the live files on activation instead of symlinking.
  opencodeMcpServers = lib.mapAttrs (
    _: server:
    lib.hm.mcp.transformMcpServer {
      inherit server;
      extraTransforms = [
        (
          s:
          let
            isRemote = s ? url && s.url != null;
          in
          {
            inherit (s) enabled;
            type = if isRemote then "remote" else "local";
          }
          // (
            if isRemote then
              {
                inherit (s) url;
                headers = s.headers or { };
              }
            else
              {
                command = [ s.command ] ++ (s.args or [ ]);
                environment = lib.hm.mcp.renderEnv (p: "{file:${p}}") (s.env or { });
              }
          )
        )
      ];
    }
  ) mcpServers;

  codexMcpServers = lib.mapAttrs (
    name: server:
    lib.hm.mcp.transformMcpServer {
      inherit server;
      exclude = [
        "headers"
        "type"
      ];
      extraTransforms = [
        (s: s // lib.optionalAttrs (s.headers or { } != { }) { http_headers = s.headers; })
        lib.hm.mcp.addType
        (lib.hm.mcp.wrapEnvFilesCommand { inherit pkgs name; })
      ];
    }
  ) mcpServers;

  codexMcpToml = (pkgs.formats.toml { }).generate "codex-mcp.toml" { mcp_servers = codexMcpServers; };

  mergeOpencode = config.programs.opencode.enable && !config.programs.opencode.enableMcpIntegration;
  mergeCodex = config.programs.codex.enable && !config.programs.codex.enableMcpIntegration;
in
{
  home.file = lib.optionalAttrs (mcpServers != { }) {
    ".pi/agent/mcp.json".text = builtins.toJSON { mcpServers = piMcpServers; };
  };

  home.activation = lib.mkIf (mcpServers != { } && (mergeOpencode || mergeCodex)) {
    mergeAgentMcp = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
      if [[ ! -v DRY_RUN ]]; then
        ${lib.optionalString mergeOpencode ''
          opencodeCfg="${config.xdg.configHome}/opencode/opencode.json"
          if [ ! -L "$opencodeCfg" ]; then
            mkdir -p "$(dirname "$opencodeCfg")"
            [ -s "$opencodeCfg" ] || echo '{}' > "$opencodeCfg"
            # Strip trailing commas tolerated by JSONC before passing to jq.
            if ${pkgs.gnused}/bin/sed -Ez ':a;s/,([[:space:]]*[]\}])/\1/g;ta' "$opencodeCfg" \
              | ${lib.getExe pkgs.jq} --argjson mcp ${lib.escapeShellArg (builtins.toJSON opencodeMcpServers)} \
                '.mcp = ((.mcp // {}) * $mcp)' > "$opencodeCfg.tmp"; then
              mv "$opencodeCfg.tmp" "$opencodeCfg"
            else
              rm -f "$opencodeCfg.tmp"
              exit 1
            fi
          fi
        ''}
        ${lib.optionalString mergeCodex ''
          codexCfg="${config.home.homeDirectory}/.codex/config.toml"
          if [ ! -L "$codexCfg" ]; then
            mkdir -p "$(dirname "$codexCfg")"
            touch "$codexCfg"
            ${pkgs.gnused}/bin/sed -i '/^# BEGIN HM MCP$/,/^# END HM MCP$/d' "$codexCfg"
            if [ -s "$codexCfg" ] && [ -n "$(tail -c1 "$codexCfg")" ]; then
              printf '\n' >> "$codexCfg"
            fi
            {
              echo "# BEGIN HM MCP"
              cat ${codexMcpToml}
              echo "# END HM MCP"
            } >> "$codexCfg"
          fi
        ''}
      fi
    '';
  };
}
