{
  lib,
  buildGoModule,
  fetchFromGitHub,
}:

# bump to the fork's main (its own releases aren't versions, hence the regex):
#   nix run nixpkgs#nix-update -- --flake legacyPackages.x86_64-linux.loadbalance --version=branch --version-regex '^v?([0-9].*)$'
buildGoModule (finalAttrs: {
  pname = "loadbalance";
  version = "1.15.0-alpha.13-unstable-2026-12-12";

  src = fetchFromGitHub {
    owner = "qjebbs";
    repo = "sing-box";
    rev = "71668c42e9b3c60d5bad231a7caf23b330163a66";
    hash = "sha256-jtpSpYIW3oItMPcP/hGb7RbGBMPDEzu/WkZcx9FgSoo=";
  };

  vendorHash = "sha256-M4QwaFrMINcvs9QEUNtaIuXbE9Xglrcn0f3tsqQnwtM=";

  env.CGO_ENABLED = 0;
  doCheck = false;

  tags = [
    "with_gvisor"
    "with_quic"
    "with_dhcp"
    "with_wireguard"
    "with_utls"
    "with_acme"
    "with_clash_api"
    "badlinkname"
    "tfogo_checklinkname0"
  ];

  subPackages = [
    "cmd/sing-box"
  ];

  ldflags = [
    "-s"
    "-w"
    "-X=github.com/sagernet/sing-box/constant.Version=${finalAttrs.version}"
    "-checklinkname=0"
  ];

  # Rename binary to loadbalance
  postInstall = ''
    mv $out/bin/sing-box $out/bin/loadbalance
  '';

  meta = {
    description = "qjebbs's sing-box fork with load balancing support";
    homepage = "https://github.com/qjebbs/sing-box";
    license = lib.licenses.gpl3Plus;
    mainProgram = "loadbalance";
  };
})
