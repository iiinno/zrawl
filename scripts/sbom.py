#!/usr/bin/env python3
"""Zrawl の配布バイナリに入る部品の CycloneDX 1.5 SBOM を作り、ライセンスを検査する。

  python3 scripts/sbom.py                  # SBOM.cdx.json を書き直す
  python3 scripts/sbom.py --out <パス>

Zrawl・Zig・SQLite・QuickJS-NG・lexbor・libcurl-impersonate の版は、build.zig.zon と fetch-zig-deps.sh から読む。
libcurl-impersonate の中の部品と zpdf の版は下の表にあり、NOTICE と食い違えば失敗する。
次のどれかがあれば終了コード 1 で、ファイルは書かない。
コピーレフトのライセンス、licenses/ にない本文、NOTICE にない部品。
本文のファイルを持たなくてよいのは、パブリックドメインの部品だけ。

.a に LGPL のコードが残っていないことは、`zig build check-no-lgpl` が実物で調べる。
標準ライブラリだけを使い、ネットワークには出ない。
"""

from __future__ import annotations

import argparse
import json
import pathlib
import re
import sys
from typing import NamedTuple

ROOT = pathlib.Path(__file__).resolve().parents[1]
COPYLEFT = re.compile(r"\b([AL]?GPL|SSPL|EUPL|CDDL|OSL|MPL)\b", re.IGNORECASE)

PUBLIC_DOMAIN = "blessing"  # SQLite の献呈文の SPDX 識別子。

STATIC = "statically linked; built by scripts/fetch-zig-deps.sh"
CURL = ("statically linked inside libcurl-impersonate.a; "
        "built by scripts/fetch-zig-deps.sh --build-no-idn2")


class Component(NamedTuple):
    name: str
    version: str
    license: str
    purl: str
    inclusion: str
    text: str | None  # licenses/ の本文。パブリックドメインなら None。
    notice: str | None = None  # NOTICE での書き方。省くと「名前 版」。


def pinned(path: str, pattern: str) -> str:
    found = re.search(pattern, (ROOT / path).read_text(encoding="utf-8"), re.MULTILINE)
    if not found:
        sys.exit(f"sbom: {path} に {pattern} がない")
    return found[1]


def zon(field: str) -> str:
    return pinned("build.zig.zon", rf'^\s*\.{field} = "([^"]+)"')


def github(repo: str, ref: str) -> str:
    return f"pkg:github/{repo}@{ref}"


def components() -> list[Component]:
    zig = zon("minimum_zig_version")
    lexbor = pinned("scripts/fetch-zig-deps.sh", r"^LEXBOR_VERSION=v(\S+)$")
    sqlite = pinned("scripts/fetch-zig-deps.sh", r"^SQLITE_VERSION=(\S+)$")
    quickjs = pinned("scripts/fetch-zig-deps.sh", r"^QUICKJS_VERSION=v(\S+)$")
    impersonate = pinned("scripts/fetch-zig-deps.sh", r"^CURL_VERSION=v(\S+)$")
    boringssl = "156c7b75ae9b8c3b3f847acf264f17594c3859fb"
    zpdf = "7ea345807c88e85085b88acee438854ebfd16548"
    return [
        Component("lexbor", lexbor, "Apache-2.0", github("lexbor/lexbor", f"v{lexbor}"),
                  STATIC, "lexbor-Apache-2.0.txt"),
        Component("libcurl-impersonate", impersonate, "MIT",
                  github("lexiforest/curl-impersonate", f"v{impersonate}"),
                  f"{STATIC} --build-no-idn2, without libidn2 and libunistring",
                  "libcurl-impersonate-MIT.txt"),
        Component("curl", "8.23.0", "curl", github("curl/curl", "curl-8_23_0"), CURL, "curl.txt"),
        Component("boringssl", boringssl, "Apache-2.0", github("google/boringssl", boringssl),
                  CURL, "boringssl-Apache-2.0.txt", f"BoringSSL at {boringssl}"),
        Component("nghttp2", "1.63.0", "MIT", github("nghttp2/nghttp2", "v1.63.0"),
                  CURL, "nghttp2-MIT.txt"),
        Component("nghttp3", "1.15.0", "MIT", github("ngtcp2/nghttp3", "v1.15.0"),
                  CURL, "nghttp3-MIT.txt"),
        Component("ngtcp2", "1.20.0", "MIT", github("ngtcp2/ngtcp2", "v1.20.0"),
                  CURL, "ngtcp2-MIT.txt"),
        Component("brotli", "1.2.1", "MIT", github("google/brotli", "v1.2.1"),
                  CURL, "brotli-MIT.txt"),
        Component("c-ares", "1.34.9", "MIT", github("c-ares/c-ares", "v1.34.9"),
                  CURL, "c-ares-MIT.txt"),
        Component("zlib", "1.4", "Zlib", github("madler/zlib", "v1.4"), CURL, "zlib.txt"),
        Component("zstd", "1.6.0", "BSD-3-Clause", github("facebook/zstd", "v1.6.0"),
                  CURL, "zstd-BSD-3-Clause.txt", "Zstandard 1.6.0"),
        Component("llvm-cxx-runtime", f"bundled with Zig {zig}", "Apache-2.0 WITH LLVM-exception",
                  "pkg:generic/llvm-cxx-runtime",
                  "libc++, libc++abi and libunwind, statically linked inside libcurl-impersonate.a",
                  "llvm-Apache-2.0-with-LLVM-exception.txt",
                  f"LLVM C++ runtime (libc++, libc++abi, libunwind) bundled with Zig {zig}"),
        Component("zig", zig, "MIT", f"pkg:generic/zig@{zig}",
                  "standard library and compiler-rt, compiled into the binary", "zig-MIT.txt"),
        Component("sqlite", sqlite, PUBLIC_DOMAIN, f"pkg:generic/sqlite@{sqlite}",
                  "amalgamation from scripts/fetch-zig-deps.sh, compiled into the binary", None),
        Component("quickjs-ng", quickjs, "MIT AND Unicode-3.0",
                  github("quickjs-ng/quickjs", f"v{quickjs}"),
                  "source from scripts/fetch-zig-deps.sh, compiled into the binary",
                  "quickjs-ng-MIT.txt"),
        Component("zpdf", zpdf, "CC0-1.0", github("Lulzx/zpdf", zpdf),
                  "modified source in src/pdf/, compiled into the binary",
                  "zpdf-CC0-1.0.txt", f"zpdf at {zpdf}"),
    ]


def problems(found: list[Component]) -> list[str]:
    notice = " ".join((ROOT / "NOTICE").read_text(encoding="utf-8").lower().split())
    out = []
    for c in found:
        if COPYLEFT.search(c.license):
            out.append(f"{c.name}: コピーレフトのライセンス {c.license}")
        if c.text is None:
            if c.license != PUBLIC_DOMAIN:
                out.append(f"{c.name}: licenses/ の本文が決まっていない")
        elif not (ROOT / "licenses" / c.text).is_file():
            out.append(f"{c.name}: licenses/{c.text} がない")
        line = f"{c.name} {c.version}" if c.notice is None else c.notice
        if not re.search(rf"(?<![\w-]){re.escape(line.lower())}(?![\w.]*\w)", notice):
            out.append(f"{c.name}: NOTICE に「{line}」がない")
    return out


def document(found: list[Component]) -> dict:
    return {
        "bomFormat": "CycloneDX",
        "specVersion": "1.5",
        "version": 1,
        "metadata": {"component": {"type": "application", "name": "zrawl", "version": zon("version")}},
        "components": [{
            "type": "library",
            "name": c.name,
            "version": c.version,
            "purl": c.purl,
            "licenses": [{"expression": c.license}],
            "properties": [{"name": "inclusion", "value": c.inclusion}],
        } for c in found],
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--out", type=pathlib.Path, default=ROOT / "SBOM.cdx.json")
    args = parser.parse_args()
    found = components()
    bad = problems(found)
    for problem in bad:
        print(f"sbom: {problem}", file=sys.stderr)
    if bad:
        return 1
    args.out.write_text(json.dumps(document(found), ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
    print(f"sbom: OK({len(found)} 部品、コピーレフト 0 件)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
