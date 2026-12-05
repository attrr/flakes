{ lib, pkgs, ... }:
let
  # askpass for ssh-agent key confirmation dialogs (e.g. KeePassXC ssh-add -c)
  ssh-confirm = pkgs.writeShellApplication {
    name = "ssh-confirm";
    runtimeInputs = with pkgs; [
      zenity
      gnugrep
    ];
    text = builtins.readFile ./ssh-confirm.sh;
  };
  askpass = {
    SSH_ASKPASS = lib.getExe ssh-confirm;
    SSH_ASKPASS_REQUIRE = "force";
  };
in
{
  home.sessionVariables = askpass // {
    SSH_AUTH_SOCK = "$XDG_RUNTIME_DIR/ssh-agent.socket";
  };

  # ssh-agent runs under systemd, not the login shell
  systemd.user.sessionVariables = askpass;

  services.ssh-agent = {
    enable = true;
    socket = "ssh-agent.socket";
  };
}
