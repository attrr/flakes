{ pkgs, lib, ... }:
let
  p7z = pkgs.symlinkJoin {
    name = "7zz-with-alias";
    paths = [ pkgs._7zz ];
    postBuild = lib.concatMapStringsSep "\n" (alias: "ln -s $out/bin/7zz $out/bin/${alias}") [
      "7z"
      "7za"
      "7zr"
    ];
  };
in
{
  nixpkgs.allowUnfree.packages = [ pkgs.unrar ];
  home.packages = with pkgs; [
    ouch
    zip
    unzip
    p7z
    unrar
    xz
    zstd
    lz4
    gnutar
    gzip
    bzip2
    libarchive # bsdtar
  ];
}
