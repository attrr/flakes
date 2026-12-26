{
  lib,
  buildGoModule,
}:

buildGoModule {
  pname = "pkt-relay";
  version = "0.1.0";

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./go.mod
      ./main.go
      ./crypto.go
      ./fec.go
      ./icmp.go
      ./session.go
      ./udpfec.go
      ./relay_test.go
    ];
  };

  vendorHash = null;
  env.CGO_ENABLED = 0;

  ldflags = [
    "-s"
    "-w"
  ];

  meta = {
    description = "Authenticated UDP packet relay over ICMPv4/ICMPv6 or ordered GF(2) UDP-FEC";
    license = lib.licenses.mit;
    mainProgram = "pkt-relay";
    platforms = lib.platforms.linux;
  };
}
