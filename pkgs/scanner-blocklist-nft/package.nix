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
    rev = "8bd204821679b1bcdf8516cc88e1cbac5da461e0";
    hash = "sha256-fYu6D+O6Dt96J+Mf6lghbRVRHPas1je0g4lokdtT8j4=";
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
