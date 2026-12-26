{
  lib,
  python3Packages,
  openssh,
  vars ? null,
}:
python3Packages.buildPythonApplication {
  pname = "drifting";
  version = "0.4.0";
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

  makeWrapperArgs =
    lib.optionals (vars != null) [
      "--prefix"
      "PATH"
      ":"
      (lib.makeBinPath [ vars ])
    ]
    ++ [
      "--suffix"
      "PATH"
      ":"
      (lib.makeBinPath [ openssh ])
    ];

  meta.mainProgram = "drifting";
}
