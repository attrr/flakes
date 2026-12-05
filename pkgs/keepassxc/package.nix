{
  prev,
  fetchpatch2,
}:
prev.keepassxc.overrideAttrs (old: {
  patches = (old.patches or [ ]) ++ [
    (fetchpatch2 {
      url = "https://github.com/keepassxreboot/keepassxc/commit/4948f512e0319ecaf39aaa3373277dabc4cd1a05.patch";
      hash = "sha256-Iy4gFtrn3Ldr+E/3rrsW5ZQ8XWdK3t0WsjG2RSpxLQQ=";
    })
  ];
})
