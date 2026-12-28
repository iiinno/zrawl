#!/usr/bin/env bash
# zrawl が静的リンクする C ライブラリを、版を固定して用意する。
#
#   scripts/fetch-zig-deps.sh                  # SQLite・QuickJS-NG・lexbor を用意し、libcurl-impersonate は配布物を取る
#   scripts/fetch-zig-deps.sh --build-no-idn2  # libcurl-impersonate も libidn2 抜きでソースから作る
#   scripts/fetch-zig-deps.sh --sqlite-only    # SQLite のソースだけを取る
#   scripts/fetch-zig-deps.sh --force          # 用意済みでも作り直す
#   scripts/fetch-zig-deps.sh --jobs 4         # 並列数(環境変数 JOBS と同じ)
#
# 配布物の libcurl-impersonate.a には libidn2 と libunistring(LGPL-3.0-or-later または
# GPL-2.0-or-later)が静的に入っている。手元の開発と試験にだけ使う。
# 配布するバイナリには --build-no-idn2 で作ったものを使う。
#
# ここまでは Linux x86_64 / aarch64 の話である。macOS と Windows では、配布物が初めから libidn2 を含まないので、
# --build-no-idn2 を付けても付けなくても、配布物をそのまま使う。lexbor は cmake を使わず zig でまとめる。
# Windows では Git Bash から動かす。
#
# 置き場所は build.zig の既定と同じ ~/.cache/zrawl-zig-deps。変えるときは DEPS_DIR と
# `zig build -Ddeps-dir=` に同じ場所を渡す。その下の sqlite3/、quickjs-ng/、
# lexbor/、libcurl-impersonate/ は、このスクリプトが丸ごと置き換える。
#
# 環境変数: DEPS_DIR, JOBS(既定 2), MEM_MAX(既定 4G), ZIG_BIN(--build-no-idn2 と、Linux のほかで使う)
# 必要なもの: curl openssl unzip。--sqlite-only のほかでは git も、Linux ではさらに cmake make cc flock も、
# そこで --build-no-idn2 を付けると ninja perl patch bzip2 nm objcopy も要る。
set -euo pipefail

# ハッシュは https://sqlite.org/download.html に載っている SHA3-256。
SQLITE_VERSION=3.55.0
SQLITE_URL=https://www.sqlite.org/2026/sqlite-amalgamation-3550000.zip
SQLITE_SHA3_256=d1ae05ff834bde94ce8d795034d3727ea12fae09711b96703539ba580b824214
# コミット 1be9d97be830a174ac53ff64fa3d819d264c62df のソース一式。
QUICKJS_VERSION=v0.19.0
QUICKJS_URL=https://github.com/quickjs-ng/quickjs/archive/refs/tags/v0.19.0.tar.gz
QUICKJS_SHA256=99e20b45dc75293abad3a795957de1a5302e16bdbc707c93550aaf20c9891baf
LEXBOR_VERSION=v3.0.0
LEXBOR_COMMIT=2ae88a1c6b5261830eff73ee12bb3cdf805f3cfe
CURL_VERSION=v2.5.0
CURL_COMMIT=75bc7621008f3722d4d5ce78876088ad2db8c8f9
CURL_REPO=https://github.com/lexiforest/curl-impersonate

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEPS_DIR="${DEPS_DIR:-$HOME/.cache/zrawl-zig-deps}"
JOBS="${JOBS:-2}"
MEM_MAX="${MEM_MAX:-4G}"

die() { echo "fetch-zig-deps: $*" >&2; exit 1; }
need() { local c; for c in "$@"; do command -v "$c" >/dev/null || die "$c がない"; done; }

no_idn2=0; sqlite_only=0; force=0
while [ $# -gt 0 ]; do
  case "$1" in
    --build-no-idn2) no_idn2=1 ;;
    --sqlite-only) sqlite_only=1 ;;
    --force) force=1 ;;
    --jobs) shift; JOBS="${1:-}" ;;
    -h|--help) sed -n '2,/^set -e/{/^#/s/^# \{0,1\}//p}' "$0"; exit 0 ;;
    *) die "知らない引数: $1" ;;
  esac
  shift
done
[ "$no_idn2$sqlite_only" != 11 ] || die "--build-no-idn2 と --sqlite-only は一緒に使えない"
[[ "$JOBS" =~ ^[1-9][0-9]*$ ]] || die "並列数は 1 以上の整数で渡す"
os=other
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64) os=linux; CURL_ASSET=x86_64-linux-gnu
    CURL_SHA256=8bc741efc6f69b3b695f0ae96301ce49e21ff80762de431db0fa75adb93c92be ;;
  Linux-aarch64) os=linux; CURL_ASSET=aarch64-linux-gnu
    CURL_SHA256=280b927136ebd8496941a545c2ba3de1150ad064c1d2efe100b796df82845097 ;;
  Darwin-arm64) CURL_ASSET=arm64-macos
    CURL_SHA256=4ff4df4624f86faa3c50936d097b0ca141c47edeaf2943b095ddd836c6fdb106 ;;
  Darwin-x86_64) CURL_ASSET=x86_64-macos
    CURL_SHA256=785605188fed2918cf02f9e32a8167f60d7e131e61db6fa46b360e8df874710e ;;
  MINGW64*-x86_64|MSYS*-x86_64) os=windows; CURL_ASSET=x86_64-win32
    CURL_SHA256=255e8ba7a39f001480e5d0d24b1e999fe2a2ecad21e766eafdeaea8091c58e1b ;;
  *) die "Linux x86_64 / aarch64、macOS、Windows x86_64 だけに対応している" ;;
esac

# check_sha256 <ハッシュ> <ファイル>
check_sha256() {
  local actual
  if command -v sha256sum >/dev/null; then actual="$(sha256sum < "$2")"; else actual="$(shasum -a 256 < "$2")"; fi
  [ "${actual%% *}" = "$1" ] || die "$(basename "$2") の SHA-256 が違う: ${actual%% *}"
}

# macOS に付いてくる openssl は、SHA-3 を持たないことがある。
sha3_256() {
  openssl dgst -sha3-256 -r "$1" 2>/dev/null ||
    python3 -c 'import hashlib, sys; print(hashlib.sha3_256(open(sys.argv[1], "rb").read()).hexdigest())' "$1"
}

find_zig() {
  zig_bin="${ZIG_BIN:-$HOME/.local/bin/zig}"
  [ -x "$zig_bin" ] || zig_bin="$(command -v zig)" || die "zig がない(ZIG_BIN で場所を渡す)"
}

# ビルドがメモリを使い切っても、ほかのプロセスを巻き込まない。
# CI のように利用者の systemd がない環境では、制限なしで動かす。
if systemd-run --user --scope --quiet true 2>/dev/null; then
  limited() {
    systemd-run --user --scope --quiet -p "MemoryMax=$MEM_MAX" -p MemorySwapMax=0 -- nice -n 10 "$@"
  }
else
  limited() { nice -n 10 "$@"; }
fi

# checkout <URL> <コミット> <置き場所>
checkout() {
  git init -q "$3"
  # Windows の git は、改行を書き換えることがある。
  git -C "$3" config core.autocrlf false
  git -C "$3" fetch -q --depth 1 "$1" "$2"
  git -C "$3" checkout -q FETCH_HEAD
  [ "$(git -C "$3" rev-parse HEAD)" = "$2" ] || die "$1 のコミットが $2 と違う"
}

# 作り終えたものだけに印があるので、途中で止まっても次の実行でやり直せる。
ready() { [ "$force" = 0 ] && [ "$(cat "$DEPS_DIR/$1/.zrawl-version" 2>/dev/null)" = "$2" ]; }

# publish <名前> <出来上がった場所> <印>
publish() {
  echo "$3" > "$2/.zrawl-version"
  rm -rf -- "${DEPS_DIR:?}/$1"
  mv -- "$2" "$DEPS_DIR/$1"
  echo "用意した: $DEPS_DIR/$1 ($3)"
}

# same_text <取得したライセンス> <licenses/ の名前>
same_text() {
  # Windows の配布物は、改行が CRLF になっている。
  tr -d '\r' < "$1" | cmp -s - "$ROOT/licenses/$2" || die "licenses/$2 が $(basename "$1") と違う。NOTICE と一緒に直す"
}

# amalgamation は build.zig がコンパイルするので、ここではビルドしない。
fetch_sqlite() {
  local archive="$work/sqlite.zip" out="$work/sqlite3" actual
  curl -fsSL --retry 3 -o "$archive" "$SQLITE_URL"
  actual="$(sha3_256 "$archive")"
  [ "${actual%% *}" = "$SQLITE_SHA3_256" ] || die "SQLite の SHA3-256 が違う: ${actual%% *}"
  mkdir "$out"
  if [ "$os" = windows ]; then
    # Git Bash に unzip はないが、Windows の tar は zip も読める。
    "$(cygpath "$SYSTEMROOT")/System32/tar.exe" -xf "$archive" -C "$out" --strip-components 1 '*/sqlite3.c' '*/sqlite3.h'
  else
    unzip -q -j "$archive" '*/sqlite3.c' '*/sqlite3.h' -d "$out"
  fi
  grep -q "^#define SQLITE_VERSION  *\"$SQLITE_VERSION\"" "$out/sqlite3.h" || die "SQLite の版が $SQLITE_VERSION と違う"
  publish sqlite3 "$out" "$SQLITE_VERSION"
}

# SQLite と同じく build.zig がコンパイルするので、ソースと見出しだけを置く。
fetch_quickjs() {
  local archive="$work/quickjs.tar.gz" src="$work/quickjs-src" out="$work/quickjs-ng"
  curl -fsSL --retry 3 -o "$archive" "$QUICKJS_URL"
  check_sha256 "$QUICKJS_SHA256" "$archive"
  mkdir "$src" "$out"
  tar -xzf "$archive" -C "$src" --strip-components=1 --no-same-owner
  same_text "$src/LICENSE" quickjs-ng-MIT.txt
  cp "$src"/{quickjs,dtoa,libregexp,libunicode}.c "$src"/*.h "$src/LICENSE" "$out/"
  publish quickjs-ng "$out" "$QUICKJS_VERSION"
}

fetch_lexbor() {
  local src="$work/lexbor"
  checkout https://github.com/lexbor/lexbor "$LEXBOR_COMMIT" "$src"
  same_text "$src/LICENSE" lexbor-Apache-2.0.txt
  if [ "$os" != linux ]; then
    build_lexbor_with_zig "$src"
    publish lexbor "$src" "$LEXBOR_VERSION"
    return
  fi
  cmake -S "$src" -B "$src/build" -DCMAKE_BUILD_TYPE=Release \
    -DLEXBOR_BUILD_SHARED=OFF -DLEXBOR_BUILD_STATIC=ON >/dev/null
  limited cmake --build "$src/build" --parallel "$JOBS" >/dev/null
  [ -f "$src/build/liblexbor_static.a" ] || die "liblexbor_static.a ができていない"
  publish lexbor "$src" "$LEXBOR_VERSION"
}

# build_lexbor_with_zig <ソース>
# build.zig と同じ zig でまとめるので、C ライブラリの食い違いが起きない。
build_lexbor_with_zig() {
  local port=posix target=native zig_bin
  # Windows の既定は MSVC で、build.zig の gnu と合わない。
  if [ "$os" = windows ]; then port=windows_nt; target=x86_64-windows-gnu; fi
  find_zig
  mkdir "$1/build"
  # Windows のコマンド行には長さの上限があるので、相対パスで渡す。
  (cd "$1/source" && limited "$zig_bin" build-lib -OReleaseFast -target "$target" -mcpu baseline -lc -I . \
    -cflags -std=c99 -DLEXBOR_STATIC -- \
    $(find lexbor -name '*.c' -not -path '*/ports/*') $(find "lexbor/ports/$port" -name '*.c') \
    --name lexbor_static -femit-bin=../build/liblexbor_static.a)
}

# 同梱のライセンスが、licenses/ に全部そろっているか。
check_curl_licenses() {
  local file target
  for file in "$1"/LICENSE*; do
    case "$(basename "$file")" in
      LICENSE) target=libcurl-impersonate-MIT.txt ;;
      LICENSE_BORINGSSL) target=boringssl-Apache-2.0.txt ;;
      LICENSE_BROTLI) target=brotli-MIT.txt ;;
      LICENSE_CARES) target=c-ares-MIT.txt ;;
      LICENSE_CURL) target=curl.txt ;;
      LICENSE_NGHTTP2) target=nghttp2-MIT.txt ;;
      LICENSE_NGHTTP3) target=nghttp3-MIT.txt ;;
      LICENSE_NGTCP2) target=ngtcp2-MIT.txt ;;
      LICENSE_ZLIB) target=zlib.txt ;;
      LICENSE_ZSTD) target=zstd-BSD-3-Clause.txt ;;
      LICENSE_LIBIDN2_*)
        [ "$no_idn2" = 0 ] || die "libidn2 抜きのはずなのに $(basename "$file") がある"
        continue ;;
      *) die "licenses/ に対応のない $(basename "$file") がある" ;;
    esac
    same_text "$file" "$target"
  done
}

fetch_curl() {
  local out="$work/curl" archive="$work/curl.tar.gz"
  curl -fsSL --retry 3 -o "$archive" \
    "$CURL_REPO/releases/download/$CURL_VERSION/libcurl-impersonate-$CURL_VERSION.$CURL_ASSET.tar.gz"
  check_sha256 "$CURL_SHA256" "$archive"
  mkdir "$out"
  tar -xzf "$archive" -C "$out" --no-same-owner
  check_curl_licenses "$out"
  if [ "$os" != linux ]; then
    publish libcurl-impersonate "$out" "$CURL_VERSION-no-idn2"
    return
  fi
  publish libcurl-impersonate "$out" "$CURL_VERSION"
  echo "注意: この libcurl-impersonate は libidn2 を含む。配布には --build-no-idn2 を使う" >&2
}

# 上流の .github/workflows/build.yml の Linux と同じ手順で、USE_LIBIDN2 だけを切る。
build_curl() {
  local src="$work/curl-src" prefix="$work/prefix" out="$work/curl" lib runtime=()
  local zig_bin
  find_zig
  checkout "$CURL_REPO" "$CURL_COMMIT" "$src"

  # 上流の zigshim は PATH の zig を呼び、ZIG_FLAGS を空白で区切って渡す。
  # BoringSSL は __FILE__ をバイナリに残すので、手元の絶対パスを消しておく。
  mkdir "$work/bin"
  ln -s "$(readlink -f "$zig_bin")" "$work/bin/zig"
  export PATH="$work/bin:$PATH" ZIG_FLAGS="-target ${CURL_ASSET}.2.17.0 -ffile-prefix-map=$work=."
  export CC="$src/zigshim/cc" CXX="$src/zigshim/cxx" AR="$src/zigshim/ar"

  # 子のビルドの並列数は JOBS ではなく SUBJOBS が決め、既定は全コアになる。
  local args="-G Ninja -DCMAKE_INSTALL_PREFIX=$prefix -DUSE_LIBIDN2=OFF -DSUBJOBS=$JOBS"
  args+=" -DCMAKE_SYSTEM_NAME=Linux -DCMAKE_SYSTEM_PROCESSOR=${CURL_ASSET%%-*}"
  args+=" -DCURL_CA_PATH=/etc/ssl/certs -DCURL_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt"
  limited make -C "$src" build BUILD_DIR=build JOBS=1 CMAKE_CONFIGURE_ARGS="$args"
  make -C "$src" checkbuild BUILD_DIR=build CHECK_IDN=0
  limited make -C "$src" install-strip BUILD_DIR=build JOBS=1 CMAKE_CONFIGURE_ARGS="$args"
  cmake -P "$src/build/CollectLicenses.cmake"

  mkdir "$out"
  cp -r "$prefix/include" "$src"/build/licenses/LICENSE* "$out/"
  cp -P "$prefix"/lib/libcurl-impersonate.so* "$out/"

  # CMake が作る .a は curl だけを含む。build.zig は 1 つの .a だけをリンクするので、
  # 依存と C++ の実行時ライブラリを 1 つのオブジェクトにまとめる。
  local archives=("$prefix/lib/libcurl-impersonate.a") deps="$src/build/deps/install/lib"
  for lib in z zstd brotlidec brotlicommon brotlienc nghttp2 nghttp3 ngtcp2 \
             ngtcp2_crypto_boringssl ssl crypto cares; do
    archives+=("$deps/lib$lib.a")
  done
  "$CXX" '-###' -shared -o "$work/probe.so" "${archives[0]}" > "$work/link.txt" 2>&1
  # Zig のキャッシュが今のフォルダの中にあると、Zig はここからの相対パスを表示する。
  for lib in 'libc\+\+' 'libc\+\+abi' libunwind; do
    runtime+=("$(grep -oE "[^[:space:]\"]+/$lib\.a" "$work/link.txt" | sed -n 1p)")
    [ -f "${runtime[-1]}" ] || die "zig の C++ の実行時ライブラリ($lib)が見つからない"
  done
  limited "$CC" -r -o "$work/libcurl-impersonate.full.o" \
    -Wl,--whole-archive "${archives[@]}" -Wl,--no-whole-archive \
    -Wl,--start-group "${runtime[@]}" -Wl,--end-group
  # Zig のキャッシュが空だと C++ の実行時ライブラリをここで作るので、そのデバッグ情報に作業場所のパスが入る。
  # 上流の install-strip は .so のデバッグ情報を落とさない。
  objcopy --strip-debug "$work/libcurl-impersonate.full.o"
  objcopy --strip-debug "$(readlink -f "$out/libcurl-impersonate.so")"
  "$AR" rcs "$out/libcurl-impersonate.a" "$work/libcurl-impersonate.full.o"

  check_no_idn2 "$out"
  if grep -aqF "$DEPS_DIR/.work." "$out/libcurl-impersonate.a" "$out/libcurl-impersonate.so"; then
    die "手元の絶対パスがライブラリに残っている"
  fi
  check_curl_licenses "$out"
  publish libcurl-impersonate "$out" "$CURL_VERSION-no-idn2"
  sha256sum "$DEPS_DIR/libcurl-impersonate/libcurl-impersonate.a"
}

# libidn2 と、一緒に入る libunistring の関数が残っていないか。
# nm を grep -q へ直接つなぐと、見つけたときの SIGPIPE が pipefail で失敗に化けるので、一度書き出す。
check_no_idn2() {
  nm "$1/libcurl-impersonate.a" > "$work/symbols.txt"
  nm -D "$1/libcurl-impersonate.so" >> "$work/symbols.txt"
  grep -q ' T curl_easy_init$' "$work/symbols.txt" || die "シンボルを読めていない"
  if grep -E 'idn2_|uninorm_| T u(8|16|32)_' "$work/symbols.txt" >&2; then
    die "libidn2 か libunistring が残っている"
  fi
  if grep -E ' U (_Z|__cxa|__gxx|_Unwind)' "$work/symbols.txt" >&2; then
    die "C++ の実行時ライブラリをまとめきれていない"
  fi
}

need curl openssl
[ "$os" = windows ] || need unzip
[ "$sqlite_only" = 1 ] || need git
if [ "$os" = linux ]; then
  need flock
  [ "$sqlite_only" = 1 ] || need cmake make cc sha256sum
  [ "$no_idn2" = 0 ] || need ninja perl patch bzip2 nm objcopy
else
  # 配布物に libidn2 のライセンスがあれば、check_curl_licenses が止める。
  no_idn2=1
fi

mkdir -p "$DEPS_DIR"
if [ "$os" = linux ]; then
  exec 9>"$DEPS_DIR/.lock"
  flock 9
fi
work="$(mktemp -d "$DEPS_DIR/.work.XXXXXX")"
trap 'rm -rf -- "$work"' EXIT

if ready sqlite3 "$SQLITE_VERSION"; then echo "用意済み: sqlite3 $SQLITE_VERSION"; else fetch_sqlite; fi
[ "$sqlite_only" = 0 ] || exit 0
if ready quickjs-ng "$QUICKJS_VERSION"; then echo "用意済み: quickjs-ng $QUICKJS_VERSION"; else fetch_quickjs; fi
if ready lexbor "$LEXBOR_VERSION"; then echo "用意済み: lexbor $LEXBOR_VERSION"; else fetch_lexbor; fi
if ready libcurl-impersonate "$CURL_VERSION-no-idn2"; then
  echo "用意済み: libcurl-impersonate $CURL_VERSION(libidn2 なし)"
elif [ "$no_idn2" = 1 ] && [ "$os" = linux ]; then
  build_curl
elif ready libcurl-impersonate "$CURL_VERSION"; then
  echo "用意済み: libcurl-impersonate $CURL_VERSION(libidn2 あり。配布には使わない)"
else
  fetch_curl
fi
