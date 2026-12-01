{
  lib,
  stdenvNoCC,
  fetchurl,
  python3,
  libxml2,
}:

# Fedora's CJK fontconfig rules, from its dist-git
let
  distgit =
    pkg: rev: file: hash:
    fetchurl {
      name = file;
      url = "https://src.fedoraproject.org/rpms/${pkg}/raw/${rev}/f/${file}";
      inherit hash;
    };

  sans = distgit "google-noto-sans-cjk-vf-fonts" "55a1e9ca72fc0e17f51fbefb04e2a1de471db3f8";
  serif = distgit "google-noto-serif-cjk-vf-fonts" "d54c5e61022ba460a3e44a54e8b6d84c02fa8ef4";
  droid = distgit "google-droid-fonts" "fa697baf6dd26d0e8063cf06aebc5e724b0ef6fe";

  genfontconf = sans "genfontconf.py" "sha256-En71wPsa6NBZisIQtkY3Yr9ehK561Ka84daCS085pE8=";
  confs = [
    (sans "65-google-noto-sans-cjk-vf-fonts.conf" "sha256-3srJ3RZUBWd7DcKAxibFZ2xJ9mPjLIt4lEOQR5sKqEw=")
    (sans "65-google-noto-sans-mono-cjk-vf-fonts.conf" "sha256-6BJgETQ5IhvcINfwMWbjv7hGbOmHsEYTCZVJsgOPk2A=")
    (serif "65-google-noto-serif-cjk-vf-fonts.conf" "sha256-FXujL8n5sHQFfouicflM21q0pPIt5U10IhbosXFs+7o=")
  ];

  # Fedora's fontconfig renames 65-nonlatin.conf -> 69-nonlatin.conf so
  # 69-google-droid-sans-fallback-fonts.conf precedes it; on NixOS, installing
  # it at 65-1 preserves that ordering (after 65-0-*, before 65-nonlatin.conf),
  # and extending to system-ui covers Adwaita Sans under fontconfig 2.18.
  droidConf = droid "69-google-droid-sans-fallback-fonts.conf" "sha256-QXzo6KowIAnb2Tk+VpVQl7sBQ4rYXCo5N7gsrQcC/jE=";

  # as in the specs' %prep
  gen = generic: family: ''
    python3 ${genfontconf} \
      "ja" "${generic}" "${family} JP" \
      "ko" "${generic}" "${family} KR" \
      "zh-cn:zh-sg" "${generic}" "${family} SC" \
      "zh-tw:cmn:hak:lzh:nan" "${generic}" "${family} TC" \
      "zh-hk:zh-mo:yue" "${generic}" "${family} HK" \
  '';
in
stdenvNoCC.mkDerivation {
  pname = "fedora-cjk-fontconfig";
  version = "45";

  dontUnpack = true;
  nativeBuildInputs = [
    python3
    libxml2
  ];

  buildPhase = ''
    ${gen "sans-serif" "Noto Sans CJK"} | xmllint --format - > 65-0-google-noto-sans-cjk-vf-fonts.conf
    ${gen "system-ui" "Noto Sans CJK"} | xmllint --format - > 65-0-google-noto-sans-cjk-vf-system-ui.conf
    ${gen "monospace" "Noto Sans Mono CJK"} | xmllint --format - > 65-0-google-noto-sans-mono-cjk-vf-fonts.conf
    ${gen "serif" "Noto Serif CJK"} | xmllint --format - > 65-0-google-noto-serif-cjk-vf-fonts.conf
  '';

  installPhase = ''
    install -Dm444 -t $out/etc/fonts/conf.d 65-0-*.conf
    ${lib.concatMapStrings (c: "install -Dm444 ${c} $out/etc/fonts/conf.d/${c.name}\n") confs}
    install -Dm444 ${droidConf} $out/etc/fonts/conf.d/65-1-google-droid-sans-fallback-fonts.conf
    sed 's|<string>sans-serif</string>|<string>system-ui</string>|' ${droidConf} > 65-1-google-droid-sans-fallback-system-ui.conf
    install -Dm444 -t $out/etc/fonts/conf.d 65-1-google-droid-sans-fallback-system-ui.conf
  '';

  meta = {
    description = "Fedora's fontconfig rules for Noto CJK and Droid Sans Fallback";
    license = lib.licenses.mit;
    platforms = lib.platforms.all;
  };
}
