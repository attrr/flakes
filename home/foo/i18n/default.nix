{
  config,
  pkgs,
  ...
}:
let
  rimeDataPkgs = with pkgs; [
    rime-data
    rime-ice
    rime-zhwiki
    rime-moegirl
  ];

  rimeData = pkgs.symlinkJoin {
    name = "rime-data-combined";
    paths = rimeDataPkgs;
  };

  defaultCustomYaml = ''
    patch:
      __include: rime_ice_suggestion:/
      schema_list:
        - schema: rime_ice
      menu:
        page_size: 7
  '';

  # librime does not recurse into nested import_tables, so list rime_ice's
  # cn_dicts explicitly ahead of zhwiki/moegirl to preserve rime_ice weights.
  rimeIceExtDict = ''
    ---
    name: rime_ice_ext
    version: "1"
    sort: by_weight
    import_tables:
      - cn_dicts/8105
      - cn_dicts/base
      - cn_dicts/ext
      - cn_dicts/tencent
      - cn_dicts/others
      - rime_ice
      - zhwiki
      - moegirl
    ...
  '';

  rimeIceCustomYaml = ''
    patch:
      translator/dictionary: rime_ice_ext
      translator/max_sentences: 2
      grammar:
        language: wanxiang-lts-zh-hans
        collocation_max_length: 5
        collocation_min_length: 2
        collocation_penalty: -12
        non_collocation_penalty: -12
        weak_collocation_penalty: -24
        rear_penalty: -18
      translator/contextual_suggestions: true
      translator/max_homophones: 7
      translator/max_homographs: 7
      speller/algebra/+:
        - derive/^([zcs])h/$1/
        - derive/^([zcs])([^h])/$1h$2/
        - derive/ang$/an/
        - derive/an$/ang/
        - derive/eng$/en/
        - derive/en$/eng/
        - derive/in$/ing/
        - derive/ing$/in/
        - derive/un$/uen/
        - derive/uen$/un/
        - derive/ui$/uei/
        - derive/uei$/ui/
        - derive/iu$/iou/
        - derive/iou$/iu/
      key_binder/bindings/+:
        - { when: has_menu, accept: comma, send: Page_Up }
        - { when: has_menu, accept: period, send: Page_Down }
  '';

  # amzxyz/RIME-LMDG overwrites the LTS release asset in place, so keep the
  # .gram model outside the Nix store and symlink it into both Rime user dirs.
  gramPath = "${config.xdg.dataHome}/rime-data/wanxiang-lts-zh-hans.gram";
  gramSource = config.lib.file.mkOutOfStoreSymlink gramPath;

  rimeUpdateGram = pkgs.writeShellApplication {
    name = "rime-update-gram";
    runtimeInputs = [ pkgs.curl ];
    text = ''
      gram="${gramPath}"
      url="https://github.com/amzxyz/RIME-LMDG/releases/download/LTS/wanxiang-lts-zh-hans.gram"
      mkdir -p "$(dirname "$gram")"
      tmp="$gram.tmp"
      trap 'rm -f "$tmp"' EXIT

      curl_args=(-fSL -R -o "$tmp")
      if [[ -s "$gram" ]]; then
        curl_args+=(-z "$gram")
      fi

      curl "''${curl_args[@]}" "$url"
      if [[ -s "$tmp" ]]; then
        mv -f "$tmp" "$gram"
        echo "Updated $gram"
      else
        echo "Already up to date: $gram"
      fi
    '';
  };

  # Nix store targets have epoch-0 mtime, so librime's incremental check can
  # skip recompiling build/ after config edits; clear build/ on any change.
  mkRimeUserFiles =
    prefix:
    let
      clearBuild = "rm -rf ${config.xdg.dataHome}/${prefix}/build";
    in
    {
      "${prefix}/default.custom.yaml" = {
        text = defaultCustomYaml;
        onChange = clearBuild;
      };
      "${prefix}/rime_ice_ext.dict.yaml" = {
        text = rimeIceExtDict;
        onChange = clearBuild;
      };
      "${prefix}/rime_ice.custom.yaml" = {
        text = rimeIceCustomYaml;
        onChange = clearBuild;
      };
      "${prefix}/wanxiang-lts-zh-hans.gram".source = gramSource;
    };
in
{
  imports = [
    ./sync.nix
  ];

  i18n.inputMethod.enable = true;
  i18n.inputMethod.type = "fcitx5";
  i18n.inputMethod.fcitx5 = {
    settings = {
      inputMethod = {
        "Groups/0" = {
          Name = "Default";
          "Default Layout" = "us";
          DefaultIM = "keyboard-us";
        };
        "Groups/0/Items/0".Name = "keyboard-us";
        "Groups/0/Items/1".Name = "mozc";
        "Groups/0/Items/2".Name = "rime";
      };
      globalOptions = {
        Behavior.ShareInputState = "Program";
        "Hotkey/TriggerKeys"."0" = "Super+space";
        "Hotkey/EnumerateForwardKeys"."0" = "Shift+Super+space";
      };
      addons = {
        rime.globalSection = {
          InputState = "Program";
          SwitchInputMethodBehavior = "Commit raw input";
        };
        mozc.globalSection = {
          Vertical = "False";
        };
        notifications.sections.HiddenNotifications."0" = "wayland-diagnose-gnome";
      };
    };
    addons = with pkgs; [
      (fcitx5-rime.override { inherit rimeDataPkgs; })
      fcitx5-mozc-ut
      fcitx5-gtk
    ];
  };

  xdg.dataFile = {
    "emacs/rime-data".source = "${rimeData}/share/rime-data";
  }
  // mkRimeUserFiles "fcitx5/rime"
  // mkRimeUserFiles "emacs/rime";

  nixpkgs.allowUnfree.packages = [
    pkgs.rime-moegirl
  ];

  fonts.fontconfig.enable = true;
  home.packages = with pkgs; [
    rimeUpdateGram
    adwaita-fonts
    nerd-fonts.adwaita-mono
    nerd-fonts.symbols-only
    inconsolata
    rictydiminished-with-firacode
    plemoljp
    maple-mono.truetype
    maple-mono.NF
    maple-mono.NF-CN
  ];

  dconf = {
    gnomeExtensions = [ pkgs.gnomeExtensions.kimpanel ];
    settings."org/gnome/desktop/wm/keybindings" = {
      switch-input-source = [ ];
      switch-input-source-backward = [ ];
    };
  };
}
