{
  prev,
  fetchpatch,
}:
prev.keepassxc.overrideAttrs (old: {
  patches = (old.patches or [ ]) ++ [
    (fetchpatch {
      url = "https://github.com/keepassxreboot/keepassxc/commit/4948f512e0319ecaf39aaa3373277dabc4cd1a05.patch";
      hash = "sha256-xB7oOmzVvT1uEhg6KKMpIrwBsWj+OMZUFPoQEvd71aE=";
    })
  ];
})
