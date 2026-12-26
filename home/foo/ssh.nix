{
  config,
  lib,
  pkgs,
  ...
}:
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
  systemdSshProxy =
    if config.os.isNixOS then
      "/run/current-system/systemd/lib/systemd/systemd-ssh-proxy"
    else
      "/usr/lib/systemd/systemd-ssh-proxy";
  defaultAgent = "/run/ssh-agent/agent.sock";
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

  home.file.".ssh/sockets/.keep".text = "";

  programs.ssh = {
    enable = true;
    inherit defaultAgent;

    settings = {
      "*." = {
        Compression = true;
      };

      "unix/* unix%* vsock/* vsock%* vsock-mux/* vsock-mux%*" = {
        ProxyCommand = "${systemdSshProxy} %h %p";
        ProxyUseFdpass = true;
        CheckHostIP = false;
      };

      "github.com" = {
        IdentityFile = config.programs.ssh.identities.git.resolvedFiles;
        IdentityAgent = defaultAgent;
      };

      "*" = {
        IdentitiesOnly = true;
        ServerAliveInterval = 15;
        ServerAliveCountMax = 3;
        TCPKeepAlive = false;
        ControlMaster = "auto";
        ControlPath = "~/.ssh/sockets/%r@%n-%p";
        ControlPersist = "1200";
        LogLevel = "ERROR";
        UserKnownHostsFile = [
          "~/${config.programs.ssh.knownHostsFile}"
          "~/.ssh/known_hosts"
        ];
      };
    };
  };
}
