{
  pkgs,
  config,
  ...
}:
{
  programs.git.package = pkgs.symlinkJoin {
    name = "git-utc";
    paths = [ pkgs.git ];
    nativeBuildInputs = [ pkgs.makeWrapper ];
    postBuild = ''
      wrapProgram $out/bin/git --set TZ UTC
    '';
  };

  programs.git = {
    enable = true;
    lfs.enable = true;
    signing = {
      format = "ssh";
      key = "${config.home.homeDirectory}/.ssh/keyrings/persist/sign.pub";
      signByDefault = false;
    };
    settings = {
      user = {
        name = "attrr";
        email = "110731994+attrr@users.noreply.github.com";
      };
    };
  };
}
