#!/usr/bin/env python3
"""zig-out/bin の実行ファイルに、使用許諾の文書を添えて配布物を作る。

  python3 scripts/package.py linux-x86_64    # dist/<名前>-v<版>-linux-x86_64.tar.gz
  python3 scripts/package.py windows-x86_64  # dist/<名前>-v<版>-windows-x86_64.zip

先に `zig build -Doptimize=ReleaseFast` で組んでおく。手元の利用者名を含むパスが実行ファイルに
残っていれば、何も作らずに失敗する。
"""

import pathlib
import re
import sys
import tarfile
import zipfile

ROOT = pathlib.Path(__file__).resolve().parents[1]


def main():
    platform = sys.argv[1]
    zon = (ROOT / "build.zig.zon").read_text(encoding="utf-8")
    name = re.search(r"\.name = \.(\w+),", zon)[1]
    version = re.search(r'\.version = "([^"]+)"', zon)[1]
    built = ROOT / "zig-out/bin"
    windows = platform.startswith("windows")
    programs = [built / f"{name}.exe", built / "libcurl-impersonate.dll"] if windows else [built / name]

    found = re.search(rb"/(?:home|Users)/[^/\0 ]+/|[A-Z]:\\Users\\[^\\\0 ]+", programs[0].read_bytes())
    if found:
        sys.exit(f"利用者のパスが実行ファイルに残っている: {found[0]!r}")

    papers = [ROOT / "LICENSE", ROOT / "NOTICE", ROOT / "README.md", ROOT / "README.ja.md", *sorted((ROOT / "licenses").iterdir())]
    top = f"{name}-v{version}-{platform}"
    entries = [(path, f"{top}/{path.name}", 0o755) for path in programs]
    entries += [(path, f"{top}/{path.relative_to(ROOT).as_posix()}", 0o644) for path in papers]
    out = ROOT / "dist" / (top + (".zip" if windows else ".tar.gz"))
    out.parent.mkdir(exist_ok=True)
    if windows:
        with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as archive:
            for path, inside, _ in entries:
                archive.write(path, inside)
    else:
        with tarfile.open(out, "w:gz") as archive:
            for path, inside, mode in entries:
                info = archive.gettarinfo(path, inside)
                info.mode, info.uid, info.gid, info.uname, info.gname = mode, 0, 0, "", ""
                with path.open("rb") as file:
                    archive.addfile(info, file)
    print(out.relative_to(ROOT).as_posix())


if __name__ == "__main__":
    main()
