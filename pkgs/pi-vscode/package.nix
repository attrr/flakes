{
  lib,
  fetchFromGitHub,
  esbuild,
  vscode-utils,
}:

vscode-utils.buildVscodeExtension rec {
  pname = "pi-vscode";
  version = "0.0.9";

  src = fetchFromGitHub {
    owner = "pithings";
    repo = "pi-vscode";
    tag = "v${version}";
    hash = "sha256-piG5opInZGphCcXnM4+ZZSCsbB0SD2kYkpT/ujFGe5E=";
  };

  sourceRoot = "source";

  vscodeExtPublisher = "pi0";
  vscodeExtName = "pi-vscode";
  vscodeExtUniqueId = "${vscodeExtPublisher}.${vscodeExtName}";

  nativeBuildInputs = [ esbuild ];

  buildPhase = ''
    runHook preBuild

    esbuild src/extension.ts \
      --bundle \
      --external:vscode \
      --platform=node \
      --format=cjs \
      --sourcemap \
      --outfile=dist/extension.cjs

    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall

    mkdir -p "$out/$installPrefix"
    cp -r package.json dist assets bridge README.md LICENSE "$out/$installPrefix/"

    runHook postInstall
  '';

  meta = {
    description = "Minimal VS Code extension for the Pi coding agent";
    homepage = "https://github.com/pithings/pi-vscode";
    license = lib.licenses.mit;
    platforms = lib.platforms.all;
  };
}
