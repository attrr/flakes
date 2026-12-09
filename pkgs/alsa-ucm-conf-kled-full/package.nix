{
  stdenv,
  fetchFromGitHub,
  alsa-ucm-conf,
}:

stdenv.mkDerivation {
  pname = "alsa-ucm-conf-kled-full";
  version = "0.1.0";

  src = fetchFromGitHub {
    owner = "WeirdTreeThing";
    repo = "alsa-ucm-conf-cros";
    rev = "109a49349d5a9cd1a3a3e42c88da67453bc35ce9";
    hash = "sha256-ycm4X03WbuGS1xTD6KFgdnN+rpXQYp02SPQI8Ztl07c=";
  };

  dontConfigure = true;
  dontBuild = true;

  installPhase = ''
    runHook preInstall
    target="$out/share/alsa/ucm2"
    mkdir -p "$target"

    # copy base
    cp -r --no-preserve=mode ${alsa-ucm-conf}/share/alsa/ucm2/* "$target/"

    # apply patch
    cp -rf ucm2/* "$target/"
    mkdir -p "$target/conf.d"
    [ -d "overrides" ] && cp -rf overrides/* "$target/conf.d/"

    runHook postInstall
  '';
}
