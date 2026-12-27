#!/bin/sh
# scripts/fonts.sh [brand の場所] : 組み立てた画面で使う文字だけに書体を絞り、src/fonts/ に置く
# 文章を変えたら npm run build のあとに実行し、もう一度 build する。uv が要る
set -eu
cd "$(dirname "$0")/.."
brand=${1:-../../zigxng-zrawl-promo/brand}
# 使っている文字の控え。check.mjs が、控えにない文字が画面に出ていないかを調べる
node -e 'const s=new Set(process.argv.slice(1).map(f=>require("fs").readFileSync(f,"utf8")).join(""));process.stdout.write([...s].filter(c=>c>"\u2E7F").sort().join("")+"\n")' \
  dist/index.html dist/en/index.html dist/404.html > src/fonts/chars.txt
sh "$brand/tools/subset.sh" src/fonts/Murecho.woff2 src/fonts/chars.txt &
latin='U+0020-007E,U+00A0-00FF,U+2010-2027,U+2030,U+2039,U+203A,U+2212'
for f in Archivo MartianMono; do
  uv run --quiet --with fonttools --with brotli pyftsubset "$brand/fonts/$f.ttf" --unicodes="$latin" --layout-features='*' --flavor=woff2 --output-file="src/fonts/$f.woff2" &
done
wait
ls -l src/fonts
