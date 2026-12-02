{
  lib,
  openssl,
  pkg-config,
  rustPlatform,
  xz,
  zstd,
}:

rustPlatform.buildRustPackage {
  pname = "nix-shim";
  version = "0.1.0";

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./Cargo.toml
      ./Cargo.lock
      ./src
    ];
  };

  cargoLock.lockFile = ./Cargo.lock;

  nativeBuildInputs = [ pkg-config ];
  buildInputs = [
    openssl
    xz
    zstd
  ];

  postInstall = ''
    ln -s nix-shim $out/bin/nix-store
    ln -s nix-shim $out/bin/nix-env
    ln -s nix-shim $out/bin/nix-collect-garbage
  '';

  meta = {
    description = "Minimal nix-store --serve, nix-env, and GC implementation for deploy-rs targets";
    mainProgram = "nix-shim";
    platforms = lib.platforms.linux;
  };
}
