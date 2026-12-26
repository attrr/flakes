import os
import subprocess
import sys
from pathlib import Path

import yaml

DATA_HOME = Path(os.environ.get("XDG_DATA_HOME") or (Path.home() / ".local" / "share"))
SYNC_DIR = DATA_HOME / "rime-sync"
FCITX_DIR = DATA_HOME / "fcitx5" / "rime"
EMACS_DIR = DATA_HOME / "emacs" / "rime"
SERVICE = "fcitx5-daemon.service"


def ensure_sync_dir(rime_dir: Path) -> bool:
    inst = rime_dir / "installation.yaml"
    if not inst.is_file():
        return False
    data = yaml.safe_load(inst.read_text()) or {}
    if data.get("sync_dir") != str(SYNC_DIR):
        data["sync_dir"] = str(SYNC_DIR)
        inst.write_text(yaml.safe_dump(data, sort_keys=False, allow_unicode=True))
    return True


def sync_dir(rime_dir: Path) -> bool:
    return subprocess.run(["rime_dict_manager", "-s"], cwd=rime_dir).returncode == 0


def fcitx_active() -> bool:
    cmd = ["systemctl", "--user", "is-active", "--quiet", SERVICE]
    return subprocess.run(cmd).returncode == 0


def main() -> int:
    SYNC_DIR.mkdir(parents=True, exist_ok=True)
    has_fcitx = ensure_sync_dir(FCITX_DIR)
    has_emacs = ensure_sync_dir(EMACS_DIR)
    if "--init-only" in sys.argv[1:]:
        return 0

    was_active = fcitx_active()
    if was_active:
        subprocess.run(["systemctl", "--user", "stop", SERVICE], check=True)
    fcitx_ok = True
    try:
        if has_fcitx:
            fcitx_ok = sync_dir(FCITX_DIR)
        emacs_ok = False
        if has_emacs:
            emacs_ok = sync_dir(EMACS_DIR)
            if not emacs_ok:
                print(
                    "Note: emacs/rime is locked by Emacs; run M-x rime-sync in Emacs.",
                    file=sys.stderr,
                )
        if emacs_ok and has_fcitx:
            fcitx_ok = sync_dir(FCITX_DIR) and fcitx_ok
    finally:
        if was_active:
            subprocess.run(["systemctl", "--user", "start", SERVICE], check=True)
    return 0 if fcitx_ok else 1


if __name__ == "__main__":
    os.environ.setdefault("XDG_RUNTIME_DIR", f"/run/user/{os.getuid()}")
    raise SystemExit(main())
