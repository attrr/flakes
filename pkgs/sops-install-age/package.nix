{
  lib,
  buildGoModule,
}:

buildGoModule {
  pname = "sops-install-age";
  version = "0.1.0";

  src = ./src;

  vendorHash = "sha256-0RM0oFqVWjIqiTLL9OK+NBfjXDTf0M6q6DaH83G6bGw=";

  subPackages = [ "cmd/sops-install-age" ];

  env.CGO_ENABLED = 0;

  ldflags = [
    "-s"
    "-w"
  ];

  # Run tests across all internal packages as well as cmd/sops-install-age.
  checkPhase = ''
    runHook preCheck
    go test ./...
    runHook postCheck
  '';

  meta = {
    description = "Minimal age-only SOPS secret installer for finix containers";
    mainProgram = "sops-install-age";
    platforms = lib.platforms.linux;
  };
}
