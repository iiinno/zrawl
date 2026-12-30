# Zrawl の公式サイト

Astro の静的サイトです。日本語は `/`、英語は `/en/` に出ます。

## 動かし方

Node.js 22.12 以上を使います。

```sh
npm ci
npm run dev       # 書きながら見る
npm run build     # dist/ に作る
npm run serve     # dist/ を GitHub Pages と同じ base で配る（http://127.0.0.1:4321/zrawl/）
npm run check     # 6 つの幅と日英で、はみ出し・リンク切れ・エラーを調べる（build のあとに実行する）
```

`npm run check -- --shots` を付けると、`shots/` に 1440px と 390px の全体の画像も作ります。`check` は Brave か Chromium を使います。別の場所にあるときは `CHROME_PATH` で渡します。

## 変える場所

| 変えるもの | 場所 |
|---|---|
| 持ち主、リポジトリ名、base、相方のサイト | `site.config.mjs` |
| 数字 | `src/data/facts.json` |
| 日英の文言 | `src/i18n/copy.ts` |
| 画面に出す Zrawl の出力 | `src/samples/`（取り方は中の README） |
| 動画 | `public/film/` |

### 数字

`src/data/facts.json` は、元の facts.json の写しです。新しい数字が出たら、ファイルごと置き換えて build し直します。値が `null` の項目は、枠も文も画面に出ません。文中の数字も、このファイルから入ります。

### 動画

`public/film/` に次の名前で置き、build し直します。動画と静止画の両方がそろった言語だけ、動画の帯が画面に出ます。`loop-ja.mp4` と `loop-en.mp4` はなくてもかまいません。

- `film-ja.mp4` と `poster-ja.jpg`
- `film-en.mp4` と `poster-en.jpg`
- `loop-ja.mp4` と `loop-en.mp4`: 帯に触れているあいだだけ動く、音のない短い動画
- `CREDITS.md`: 音の素材の出どころ

### 書体

`src/fonts/` には、画面に出る文字だけを入れています。文言を変えて `npm run check` が「書体にない文字」を出したら、次の順に実行します。

```sh
npm run build && npm run fonts && npm run build
```

書体の元のファイルは、このリポジトリの外にあります。`npm run fonts` を使うときの場所の渡し方は、`scripts/fonts.sh` の先頭に書いてあります。

## 公開

リポジトリの Settings → Pages で、Source を GitHub Actions にします。`main` の `site/` が変わると、`.github/workflows/pages.yml` が公開します。

## ライセンス

- コード: リポジトリと同じ BSD-3-Clause
- 書体（Archivo、Murecho、Martian Mono）: SIL Open Font License 1.1。全文は `public/licenses/`
- 画面に出す文書の抜粋: `src/samples/README.md`
