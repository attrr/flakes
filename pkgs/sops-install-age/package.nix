{
  lib,
  buildGoModule,
}:

buildGoModule {
  pname = "sops-install-age";
  version = "0.1.0";

  src = ./src;

  vendorHash = "sha256-ogJ7CFKFOm+bPGEuJ9mHwRB3sWOCWsNOcbol7xe/V1k=";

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
