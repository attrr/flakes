{
  lib,
  buildGoModule,
  fetchFromGitHub,
}:

# bump to the fork's main (its own releases aren't versions, hence the regex):
#   nix run nixpkgs#nix-update -- --flake legacyPackages.x86_64-linux.loadbalance --version=branch --version-regex '^v?([0-9].*)$'
buildGoModule (finalAttrs: {
  pname = "loadbalance";
  version = "1.15.0-alpha.13-unstable-2026-12-03";

  src = fetchFromGitHub {
    owner = "qjebbs";
    repo = "sing-box";
    rev = "f6c178328a76676842b3bb5e0b62dd3c574f8ee9";
    hash = "sha256-NCMCTvfqpurJnxd6sf7NQ/DtCJf8b3twpZSUWII98EU=";
  };

  vendorHash = "sha256-DWQNprXcoozbjZoCC4VSxqryj/aSDU/4shmPn4l6u70=";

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
