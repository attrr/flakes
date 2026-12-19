{
  lib,
  python3Packages,
  deploy-rs,
  git,
  openssh,
}:
python3Packages.buildPythonApplication {
  pname = "deploy-fleet";
  version = "0.1.0";
  pyproject = true;

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./pyproject.toml
      ./src
    ];
  };

  build-system = with python3Packages; [ setuptools ];
  dependencies = with python3Packages; [ click ];

  makeWrapperArgs = [
    "--prefix"
    "PATH"
    ":"
    (lib.makeBinPath [
      deploy-rs
      git
    ])
    "--suffix"
    "PATH"
    ":"
    (lib.makeBinPath [ openssh ])
  ];

  meta.mainProgram = "deploy-fleet";
}
