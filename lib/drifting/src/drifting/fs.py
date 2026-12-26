"""Filesystem helpers."""

import os
import tempfile
from pathlib import Path


def atomic_write_bytes(
    path: Path,
    data: bytes,
    mode: int | None = None,
    dir_mode: int | None = None,
) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    if dir_mode is not None:
        os.chmod(path.parent, dir_mode)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as fh:
            fh.write(data)
        if mode is not None:
            os.chmod(tmp_name, mode)
        os.replace(tmp_name, path)
    except BaseException:
        Path(tmp_name).unlink(missing_ok=True)
        raise


def atomic_write(path: Path, content: str, mode: int, dir_mode: int = 0o700) -> None:
    atomic_write_bytes(path, content.encode("utf-8"), mode=mode, dir_mode=dir_mode)
