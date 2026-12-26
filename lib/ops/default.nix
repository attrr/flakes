{
  lib,
  python3Packages,
  deploy-rs,
  git,
  openssh,
  vars ? null,
}:
python3Packages.buildPythonApplication {
  pname = "flakes-ops";
  version = "0.5.0";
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
    (lib.makeBinPath (
      [
        deploy-rs
        git
      ]
      ++ lib.optional (vars != null) vars
    ))
    "--suffix"
    "PATH"
    ":"
    (lib.makeBinPath [ openssh ])
  ];

  meta.mainProgram = "deploy-fleet";
}
