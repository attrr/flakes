{
  lib,
  rustc,
  stdenv,
}:

stdenv.mkDerivation {
  pname = "nix-shim";
  version = "0.1.0";

  src = ./src;

  nativeBuildInputs = [ rustc ];

  buildPhase = ''
    runHook preBuild
    rustc \
      --edition=2021 \
      -C opt-level=s \
      -C lto=yes \
      -C codegen-units=1 \
      -C panic=abort \
      -C strip=symbols \
      -o nix-shim \
      main.rs
    runHook postBuild
  '';

  doCheck = true;
  checkPhase = ''
    runHook preCheck
    rustc --edition=2021 --test -o nix-shim-test main.rs
    ./nix-shim-test
    runHook postCheck
  '';

  installPhase = ''
    runHook preInstall
    install -Dm755 nix-shim $out/bin/nix-shim
    ln -s nix-shim $out/bin/nix-store
    ln -s nix-shim $out/bin/nix-env
    ln -s nix-shim $out/bin/nix-collect-garbage
    runHook postInstall
  '';

  meta = {
    description = "Minimal nix-store --serve, nix-env, and GC implementation for deploy-rs targets";
    mainProgram = "nix-shim";
    platforms = lib.platforms.linux;
  };
}
