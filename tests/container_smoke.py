#!/usr/bin/env python3
"""配布用の zrawl を、古い glibc のコンテナの中か、この OS の上で実際に動かす。

  python3 tests/container_smoke.py    # zig-out/bin/zrawl を docker の centos:7 で動かす
  python3 tests/container_smoke.py --bin <パス> --engine podman --image <イメージ>
  python3 tests/container_smoke.py --local --bin <パス>
                                      # コンテナを使わずに動かし、Chrome の段と https も確かめる

ページはホストの 127.0.0.1 で配る。コンテナはホストのネットワークを使い、zrawl の
ほかには何も入れない。HTML、表、サイトの一覧、PDF、DOCX の取得と、読めない PDF が
型付きの失敗になることを確かめる。`--local` は、手元の Chrome で描くページと、example.com の
証明書の検査も見る(外部への要求はこの 1 回だけ)。
"""

import argparse
import http.server
import io
import json
import pathlib
import subprocess
import sys
import tempfile
import threading
import zipfile

ROOT = pathlib.Path(__file__).resolve().parents[1]
SENTENCE = "The container smoke test checks that every sentence of this page survives. "
WORD_TYPE = "application/vnd.openxmlformats-officedocument.wordprocessingml.document"


def pdf(text):
    content = f"BT /F1 12 Tf 72 700 Td ({text}) Tj ET".encode()
    objects = [b"<</Type/Catalog/Pages 2 0 R>>", b"<</Type/Pages/Count 1/Kids[3 0 R]>>",
               b"<</Type/Page/Parent 2 0 R/Contents 4 0 R/Resources<</Font<</F1 5 0 R>>>>>>",
               b"<</Length %d>>stream\n%s\nendstream" % (len(content), content),
               b"<</Type/Font/Subtype/Type1/BaseFont/Helvetica/Encoding/WinAnsiEncoding>>"]
    out, offsets = b"%PDF-1.4\n", []
    for number, body in enumerate(objects, 1):
        offsets.append(len(out))
        out += b"%d 0 obj\n%s\nendobj\n" % (number, body)
    table = b"".join(b"%010d 00000 n \n" % at for at in offsets)
    return out + b"xref\n0 6\n0000000000 65535 f \n" + table + b"trailer\n<</Size 6/Root 1 0 R>>\nstartxref\n%d\n%%%%EOF\n" % len(out)


def docx(text):
    out = io.BytesIO()
    with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as archive:
        archive.writestr("[Content_Types].xml", '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
                         f'<Override PartName="/word/document.xml" ContentType="{WORD_TYPE}.main+xml"/></Types>')
        archive.writestr("_rels/.rels", '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
                         '<Relationship Id="r1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" '
                         'Target="word/document.xml"/></Relationships>')
        archive.writestr("word/document.xml", '<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">'
                         f"<w:body><w:p><w:r><w:t>{text}</w:t></w:r></w:p></w:body></w:document>")
    return out.getvalue()


DRAWN = "<html><head><title>Drawn</title></head><body><main id=m></main><script>document.getElementById('m').innerHTML = '<p>' + 'Drawn by the browser. '.repeat(40) + (navigator.webdriver ? 'automated' : 'ordinary') + '</p>'</script></body></html>"
PAGE = f"<html><head><title>Smoke</title></head><body><article><h1>Smoke</h1><p>{SENTENCE * 8}</p><p id=last>Last words.</p></article></body></html>"
FILES = {
    "/page": ("text/html; charset=utf-8", PAGE.encode()),
    "/drawn": ("text/html; charset=utf-8", DRAWN.encode()),
    "/sitemap.xml": ("application/xml", b"<urlset xmlns='http://www.sitemaps.org/schemas/sitemap/0.9'><url><loc>http://HOST/page</loc></url></urlset>"),
    "/pdf": ("application/pdf", pdf("Text inside the smoke PDF")),
    "/cut-pdf": ("application/pdf", pdf("Text inside the smoke PDF")[:200]),
    "/docx": (WORD_TYPE, docx("Text inside the smoke document")),
}


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        kind, body = FILES.get(self.path, ("text/plain", b""))
        body = body.replace(b"HOST", self.headers.get("Host", "").encode())
        self.send_response(200 if body else 404)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--bin", type=pathlib.Path, default=ROOT / "zig-out/bin/zrawl")
    parser.add_argument("--engine", default="docker")
    parser.add_argument("--image", default="docker.io/library/centos:7")
    parser.add_argument("--local", action="store_true")
    args = parser.parse_args()
    sys.stdout.reconfigure(encoding="utf-8")

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    base = f"http://127.0.0.1:{server.server_port}"

    scratch = tempfile.TemporaryDirectory(ignore_cleanup_errors=True)
    program = str(args.bin.resolve()) if args.local else "/zrawl"
    cache = scratch.name if args.local else "/tmp/cache"
    container = [] if args.local else [args.engine, "run", "--rm", "--network", "host", "-v", f"{args.bin.resolve()}:/zrawl:ro", args.image]

    def run(*command):
        return subprocess.run([*container, *command], capture_output=True, text=True, encoding="utf-8", timeout=300)

    failed = 0

    def check(name, good, done):
        nonlocal failed
        failed += not good
        print(f"{'ok  ' if good else 'FAIL'} {name}")
        if not good:
            print(f"     exit {done.returncode}\n     {done.stdout[:600]}\n     {done.stderr[:600]}")

    if not args.local:
        libc = run("ldd", "--version")
        print((libc.stdout or libc.stderr).partition("\n")[0])
    done = run(program, "--help")
    check("--help", done.returncode == 0 and "zrawl auto" in done.stdout, done)

    # --cache-dir を渡し、組み込みの SQLite も通す。
    for name, path, options, expected in [
        ("html", "page", ("--cache-dir", cache), "Last words."),
        ("select", "page", ("--select", "#last"), "Last words."),
        ("pdf", "pdf", (), "Text inside the smoke PDF"),
        ("docx", "docx", (), "Text inside the smoke document"),
    ]:
        done = run(program, "auto", f"{base}/{path}", "--tier", "http", "--json", *options)
        answer = json.loads(done.stdout or "{}")
        check(name, done.returncode == 0 and answer.get("ok") is True and expected in answer.get("markdown", ""), done)

    done = run(program, "auto", f"{base}/cut-pdf", "--tier", "http", "--json")
    answer = json.loads(done.stdout or "{}")
    check("cut pdf is a typed failure", done.returncode == 1 and answer.get("error_kind") == "unsupported_type", done)
    done = run(program, "map", f"{base}/")
    check("map", done.returncode == 0 and f"{base}/page" in done.stdout, done)

    if args.local:
        # 確認のページは loopback にあるので、公開アドレスに限る設定は付けない。
        for tier in ("browser", "headed"):
            done = run(program, "auto", f"{base}/drawn", "--tier", tier, "--json", "--no-daemon", "--timeout-ms", "60000", "--no-cache")
            answer = json.loads(done.stdout or "{}")
            check(tier, done.returncode == 0 and "Drawn by the browser." in answer.get("markdown", "") and "ordinary" in answer.get("markdown", ""), done)
        done = run(program, "auto", "https://example.com/", "--tier", "http", "--json", "--no-cache")
        answer = json.loads(done.stdout or "{}")
        check("https", done.returncode == 0 and "Example Domain" in json.dumps(answer), done)

    server.shutdown()
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
