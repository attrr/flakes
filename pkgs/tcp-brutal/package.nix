{
  lib,
  stdenv,
  fetchFromGitHub,
  linuxPackages,
  kernelPackages ? linuxPackages,
}:
let
  inherit (kernelPackages) kernel kernelModuleMakeFlags;
in
stdenv.mkDerivation (finalAttrs: {
  pname = "tcp-brutal";
  version = "2.0.2";

  src = fetchFromGitHub {
    owner = "apernet";
    repo = finalAttrs.pname;
    tag = "v${finalAttrs.version}";
    hash = "sha256-pqCMya92D3ih/KnIeV58dA3OSvH0dQXQmcJW7CJcssM=";
  };

  nativeBuildInputs = kernel.moduleBuildDependencies;

  makeFlags = kernelModuleMakeFlags ++ [
    "-C"
    "${kernel.dev}/lib/modules/${kernel.modDirVersion}/build"
    "M=$(PWD)"
    "INSTALL_MOD_PATH=$(out)"
    "INSTALL_MOD_DIR=extra"
  ];

  buildFlags = [ "modules" ];
  installTargets = [ "modules_install" ];

  postBuild = ''
    make -C tools CC=${stdenv.cc.targetPrefix}cc
  '';

  postInstall = ''
    install -Dm755 tools/brutalctl "$out/bin/brutalctl"
  '';

  meta = {
    description = "TCP Brutal congestion control kernel module and brutalctl";
    homepage = "https://github.com/apernet/tcp-brutal";
    license = lib.licenses.gpl3Only;
    platforms = lib.platforms.linux;
    mainProgram = "brutalctl";
  };
})
