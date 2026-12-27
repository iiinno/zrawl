#!/usr/bin/env python3
"""今の姿を書いた文書が、リポジトリの実物と合っているかを調べる。

  python3 scripts/check_docs.py

1. 文書のリンクと、`docs/...` のように書いたファイルの場所が実在する。
2. docs/ の直下の Markdown が、案内(docs/README.md)に載っている。
3. 文書に書いた `zrawl <コマンド>` が、CLI(src/cli.zig)にある。
4. docs/retired.toml に載せた名前が、記録のほかに残っていない。
   旧 Rust 版の製品名と Cargo の手順もここで見つける。
5. 個人の PC とサーバーの記述がない。

docs/retired.toml の `legacy` に並べたファイルでは、5 だけを調べる。いまは空。

決まりは docs/README.md にある。標準ライブラリだけを使う。
"""

import pathlib
import re
import subprocess
import sys
import tomllib

ROOT = pathlib.Path(__file__).resolve().parents[1]
# 当時の記録。
RECORDS = ("docs/DECISIONS.md", "CHANGELOG.md")
LINK = re.compile(r"""(?:\]\(|(?:href|src|srcset)=")([^)"#?\s]+)""")
CODE_PATH = re.compile(
    r"`((?:docs|scripts|src|tests|licenses|\.github)/[\w./-]+)`")

COMMAND = re.compile(r"\bzrawl ([a-z][a-z-]*)")

# 公開リポジトリに入れない、個人の PC とサーバーの記述。例に使う名前だけを許す。
PRIVATE = re.compile(
    r"/(?:home|Users)/(?!(?:user|alice|me|u)\b)[A-Za-z0-9_.-]+/"
    r"|[A-Z]:\\+Users\\+[A-Za-z0-9_.-]+"
    r"|\w@100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.\d+\.\d+"
    r"|mcp:launch:[0-9a-f]+")


def private_uses(names):
    for name in names:
        for number, line in enumerate((text_of(name) or "").splitlines(), 1):
            if PRIVATE.search(line):
                yield f"{name}:{number}: 個人の PC かサーバーの記述がある"


def tracked():
    out = subprocess.run(["git", "ls-files", "-z"], cwd=ROOT, capture_output=True, check=True)
    names = [name for name in out.stdout.decode().split("\0") if name]
    # 消したばかりで、まだコミットしていないファイルを除く。
    return [name for name in names if (ROOT / name).is_file()]


def text_of(name):
    try:
        return (ROOT / name).read_text(encoding="utf-8")
    except UnicodeDecodeError:
        return None


def ignored(path):
    """実行すると作られ、Git には入れない場所か。"""
    return any(subprocess.run(["git", "check-ignore", "-q", form], cwd=ROOT).returncode == 0
               for form in (path, f"{path.rstrip('/')}/"))


def missing_paths(name, text):
    """文書 `name` が指していて、実在しない場所。"""
    base = (ROOT / name).parent
    targets = [(target, base / target) for target in LINK.findall(text)
               if not re.match(r"[a-z][a-z0-9+.-]*:|/", target)]
    # site/ の文書は、site/ からの場所を書く。
    homes = [ROOT, ROOT / "site"] if name.startswith("site/") else [ROOT]
    targets += [(target, next((home / target for home in homes if (home / target).exists()), ROOT / target))
                for target in CODE_PATH.findall(text)]
    return [target for target, path in targets if not path.exists() and not ignored(target)]


def cli_commands():
    """`zrawl` のサブコマンドの名前。定義の union から読む。"""
    source = text_of("src/cli.zig")
    body = source.split("pub const Command = union(enum) {", 1)[1].split("\n}", 1)[0]
    return set(re.findall(r"^    (\w+)\b", body, re.MULTILINE)) - {"help"}


def unlisted(names):
    """案内に載っていない文書。"""
    index = "docs/README.md"
    listing = text_of(index) or ""
    for name in names:
        parent, _, file = name.rpartition("/")
        if parent == "docs" and file.endswith(".md") and name != index and file not in listing:
            yield index, name


def retired_uses(rule, names):
    pattern = re.compile(rule["pattern"], re.IGNORECASE)
    skip = {"docs/retired.toml", *rule["allow"]}
    for name in names:
        if name in skip:
            continue
        if pattern.search(name):
            yield f"{name}: ファイル名"
        for number, line in enumerate((text_of(name) or "").splitlines(), 1):
            if pattern.search(line):
                yield f"{name}:{number}: {line.strip()[:120]}"


def problems():
    names = tracked()
    yield from private_uses(names)
    retired = tomllib.loads(text_of("docs/retired.toml"))
    legacy = tuple(retired.get("legacy", ()))
    for entry in legacy:
        if not (ROOT / entry).exists():
            yield f"docs/retired.toml: legacy の {entry} はもうない"
    current = [name for name in names if not name.startswith(RECORDS + legacy)]
    commands = cli_commands()
    for name in current:
        if name.endswith(".md"):
            text = text_of(name) or ""
            for target in missing_paths(name, text):
                yield f"{name}: {target} がない"
            for command in sorted(set(COMMAND.findall(text)) - commands):
                yield f"{name}: `zrawl {command}` というコマンドはない"
    for index, name in unlisted(names):
        yield f"{index}: {name} が載っていない"
    for rule in retired["retired"]:
        for use in retired_uses(rule, current):
            yield f"やめたもの({rule['decision']})が残っている: {use}"


def main():
    found = list(problems())
    for problem in found:
        print(problem)
    print(f"check_docs: {len(found)} 件" if found else "check_docs: OK")
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
