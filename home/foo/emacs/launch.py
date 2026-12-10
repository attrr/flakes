import json
import os
import subprocess
import sys

EMACSCLIENT = "emacsclient"
GUI_FRAME_EXPR = (
    "(and (seq-find (lambda (f) (and (display-graphic-p f) (not (frame-parent f)))) "
    "(frame-list)) t)"
)


def elisp_str(s: str) -> str:
    return json.dumps(s, ensure_ascii=False)


def focus_emacs() -> None:
    try:
        raw = subprocess.check_output(
            [
                "busctl",
                "--user",
                "--json=short",
                "call",
                "org.gnome.Shell",
                "/org/gnome/Shell/Extensions/Windows",
                "org.gnome.Shell.Extensions.Windows",
                "List",
            ],
            text=True,
            stderr=subprocess.DEVNULL,
        )
        wins = json.loads(json.loads(raw)["data"][0])
        for w in wins:
            if (w.get("wm_class") or "").lower() == "emacs":
                subprocess.run(
                    [
                        "busctl",
                        "--user",
                        "call",
                        "org.gnome.Shell",
                        "/org/gnome/Shell/Extensions/Windows",
                        "org.gnome.Shell.Extensions.Windows",
                        "Activate",
                        "u",
                        str(w["id"]),
                    ],
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                )
                break
    except Exception:
        pass


def gui_eval(expr: str) -> None:
    res = subprocess.run(
        [EMACSCLIENT, "--eval", GUI_FRAME_EXPR],
        capture_output=True,
        text=True,
    )
    if res.returncode == 0 and res.stdout.strip() == "t":
        subprocess.run(
            [EMACSCLIENT, "--eval", expr], stdout=subprocess.DEVNULL, check=True
        )
        focus_emacs()
    else:
        os.execvp(EMACSCLIENT, [EMACSCLIENT, "-c", "--eval", expr])


def cmd_term(args: list[str]) -> None:
    directory = None
    cmd: list[str] = []
    i = 0
    while i < len(args):
        arg = args[i]
        if arg.startswith("--working-directory="):
            directory = arg.split("=", 1)[1]
            i += 1
        elif arg == "--working-directory" and i + 1 < len(args):
            directory = args[i + 1]
            i += 2
        elif arg in ("-e", "-x", "--"):
            cmd = args[i + 1 :]
            break
        elif directory is None and (os.path.isdir(arg) or arg.startswith("file://")):
            directory = arg
            i += 1
        else:
            cmd = args[i:]
            break

    parts = ["(+term-open", elisp_str(directory) if directory else "nil"]
    parts.extend(elisp_str(a) for a in cmd)
    gui_eval(" ".join(parts) + ")")


def cmd_edit(args: list[str]) -> None:
    files = " ".join(elisp_str(a) for a in args)
    gui_eval(f"(+open-files (list {files}))")


def main() -> None:
    mode, *rest = sys.argv[1:]
    if mode == "term":
        cmd_term(rest)
    elif mode == "edit":
        cmd_edit(rest)
    else:
        raise SystemExit(f"unknown mode: {mode}")


if __name__ == "__main__":
    main()
