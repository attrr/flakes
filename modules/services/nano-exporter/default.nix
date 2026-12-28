{
  common =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      cfg = config.services.nano-exporter;
    in
    {
      options.services.nano-exporter = {
        enable = lib.mkEnableOption "nano-exporter lightweight Prometheus metrics pusher";

        package = lib.mkPackageOption pkgs "nano-exporter2" { };

        extraFlags = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          description = "Additional command-line flags passed to nano-exporter.";
        };

        nodename = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = "Override the nodename label in node_uname_info (useful when sethostname(2) is denied).";
        };

        extraCollectors = lib.mkOption {
          type = lib.types.listOf (lib.types.either lib.types.path lib.types.str);
          default = [ ];
          description = ''
            Additional executable metric collectors invoked during each push, writing
            Prometheus text exposition format to stdout. Failures are isolated per collector.
          '';
        };

        push = {
          url = lib.mkOption {
            type = lib.types.str;
            description = "Prometheus text import endpoint URL (e.g. VictoriaMetrics /api/v1/import/prometheus).";
          };

          interval = lib.mkOption {
            type = lib.types.str;
            default = "minutely";
            description = "Push schedule interval (finit/systemd calendar spec, e.g. \"minutely\").";
          };

          basicAuthUsername = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            description = "Optional HTTP basic-auth username.";
          };

          basicAuthPasswordFile = lib.mkOption {
            type = lib.types.nullOr (lib.types.either lib.types.path lib.types.str);
            default = null;
            description = "Optional path to a file containing the HTTP basic-auth password.";
          };
        };

        runtimeTools = lib.mkOption {
          type = lib.types.listOf lib.types.package;
          default = [ ];
          internal = true;
          description = "Platform shell utilities available to the push script.";
        };

        pushScript = lib.mkOption {
          type = lib.types.package;
          internal = true;
          readOnly = true;
          default = pkgs.writeShellApplication {
            name = "nano-exporter-push";
            runtimeInputs = cfg.runtimeTools ++ [
              cfg.package
              pkgs.curlMinimal
            ];
            runtimeEnv = {
              NANO_EXPORTER_URL = cfg.push.url;
              NANO_EXPORTER_NODENAME = lib.optionalString (cfg.nodename != null) cfg.nodename;
              NANO_EXPORTER_USER = lib.optionalString (
                cfg.push.basicAuthUsername != null
              ) cfg.push.basicAuthUsername;
              NANO_EXPORTER_PASSWORD_FILE = lib.optionalString (cfg.push.basicAuthPasswordFile != null) (
                toString cfg.push.basicAuthPasswordFile
              );
              NANO_EXPORTER_EXTRA_FLAGS = cfg.extraFlags;
              NANO_EXPORTER_COLLECTORS = map toString cfg.extraCollectors;
            };
            text = builtins.readFile ./push.sh;
          };
        };
      };

      config = lib.mkIf cfg.enable {
        assertions = [
          {
            assertion = cfg.push.url != "";
            message = "services.nano-exporter.push.url must be non-empty";
          }
          {
            assertion = (cfg.push.basicAuthUsername == null) == (cfg.push.basicAuthPasswordFile == null);
            message = "services.nano-exporter.push.basicAuthUsername and basicAuthPasswordFile must be set together";
          }
        ];

        users.users.nano-exporter = {
          group = "nano-exporter";
          description = "Lightweight Prometheus metrics pusher";
        };
        users.groups.nano-exporter = { };
      };
    };

  nixos =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      cfg = config.services.nano-exporter;
    in
    {
      config = lib.mkIf cfg.enable {
        services.nano-exporter.runtimeTools = [
          pkgs.coreutils
          pkgs.gnused
          pkgs.gawk
          pkgs.gzip
          config.systemd.package
        ];

        users.users.nano-exporter.isSystemUser = true;

        systemd.services.nano-exporter-push = {
          description = "Push host metrics via nano-exporter";
          after = [ "network-online.target" ];
          wants = [ "network-online.target" ];
          serviceConfig = {
            Type = "oneshot";
            User = "nano-exporter";
            Group = "nano-exporter";
            ExecStart = lib.getExe cfg.pushScript;
          };
        };

        systemd.timers.nano-exporter-push = {
          description = "Periodic nano-exporter metrics push";
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnCalendar = cfg.push.interval;
            RandomizedDelaySec = "5s";
            AccuracySec = "5s";
          };
        };
      };
    };

  finix =
    {
      config,
      lib,
      ...
    }:
    let
      cfg = config.services.nano-exporter;
    in
    {
      config = lib.mkIf cfg.enable {
        services.nano-exporter.runtimeTools = [ config.programs.coreutils.package ];
        providers.scheduler.tasks.nano-exporter-push = {
          interval = cfg.push.interval;
          user = "nano-exporter";
          command = cfg.pushScript;
        };
      };
    };
}
