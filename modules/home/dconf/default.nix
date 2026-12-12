{ config, lib, ... }:
let
  cfg = config.dconf;
  kbPrefix = "org/gnome/settings-daemon/plugins/media-keys/custom-keybindings";
in
{
  options.dconf = {
    gnomeExtensions = lib.mkOption {
      type = lib.types.listOf lib.types.package;
      default = [ ];
      description = "GNOME Shell extension packages to install and enable.";
    };

    customKeybindings = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            name = lib.mkOption {
              type = lib.types.str;
              description = "Display name shown in GNOME Settings.";
            };
            command = lib.mkOption {
              type = lib.types.str;
              description = "Command to execute when the shortcut is pressed.";
            };
            binding = lib.mkOption {
              type = lib.types.str;
              description = "Keybinding string (e.g. `<Super>Return`).";
            };
          };
        }
      );
      default = { };
      description = "GNOME custom keybindings keyed by unique dconf path slug.";
    };
  };

  config = lib.mkMerge [
    (lib.mkIf (cfg.gnomeExtensions != [ ]) {
      home.packages = cfg.gnomeExtensions;
      dconf.settings."org/gnome/shell".enabled-extensions = map (e: e.extensionUuid) cfg.gnomeExtensions;
    })

    (lib.mkIf (cfg.customKeybindings != { }) {
      dconf.settings = {
        "org/gnome/settings-daemon/plugins/media-keys".custom-keybindings = map (
          slug: "/${kbPrefix}/${slug}/"
        ) (builtins.attrNames cfg.customKeybindings);
      }
      // lib.mapAttrs' (
        slug: kb:
        lib.nameValuePair "${kbPrefix}/${slug}" {
          inherit (kb) name command binding;
        }
      ) cfg.customKeybindings;
    })
  ];
}
