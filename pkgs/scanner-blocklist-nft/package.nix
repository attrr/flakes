{
  lib,
  fetchFromGitHub,
  python3,
  runCommand,
}:
let
  src = fetchFromGitHub {
    owner = "MISP";
    repo = "misp-warninglists";
    rev = "bef9bd812251ef20246b3550b52aa9aa35299a0a";
    hash = "sha256-/nUQrGPxVnzriijkQB9Z16qvSmonRld+JyRsqZ2uLs0=";
  };
in
runCommand "scanner-blocklist-nft"
  {
    nativeBuildInputs = [ python3 ];
    meta = {
      description = "nftables ruleset dropping known scanner IP ranges from MISP warninglists";
      homepage = "https://github.com/MISP/misp-warninglists";
      platforms = lib.platforms.all;
    };
  }
  ''
    python3 ${./generate.py} "${src}/lists" "$out"
  ''
