# input method and fonts
{ pkgs, lib, ... }:
{
  i18n.defaultLocale = "en_US.UTF-8";

  # timezone
  time.timeZone = lib.mkDefault "Asia/Hong_Kong";
  programs.zsh.interactiveShellInit = ''
    export TZ=UTC
  '';

  i18n.inputMethod = {
    enable = true;
    type = "fcitx5";
    fcitx5.waylandFrontend = true;
  };

  fonts.packages = with pkgs; [
    noto-fonts
    noto-fonts-cjk-sans
    noto-fonts-cjk-serif
    noto-fonts-color-emoji
    liberation_ttf
    dejavu_fonts
    droid-sans-fallback
  ];

  fonts.fontconfig.defaultFonts = {
    sansSerif = [ "Noto Sans" ];
    serif = [ "Noto Serif" ];
    monospace = [ "Noto Sans Mono" ];
    emoji = [ "Noto Color Emoji" ];
  };
  fonts.fontconfig.confPackages = [ pkgs.fedora-cjk-fontconfig ];
}
