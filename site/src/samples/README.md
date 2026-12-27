# 画面に出す Zrawl の出力

どれも 2026-12-27 に Zrawl を実際に動かして取った出力です。取り直すときは、同じコマンドで作り直します。

| ファイル | 取り方 |
|---|---|
| `react-ja.md` | `zrawl auto https://ja.react.dev/learn/keeping-components-pure --keep-title` |
| `react-en.md` | `zrawl auto https://react.dev/learn/keeping-components-pure --keep-title` |
| `react-*.outline.txt` | 同じ URL に `--outline` を付けた出力 |
| `react-*.html.json` | 同じページの元の HTML から、設定・メニュー・目次・フッター・スクリプトの先頭を抜いたもの |
| `pipe.json` | `zigxng search "sqlite write-ahead logging checkpoint" --urls-only` の 5 件を `zrawl auto --stdin --public-only` に渡した結果から、URL・題名・使った方法・成否を抜いたもの |

`--query` と `--select` で返る節の番号は `src/components/Page.astro` に書いてあります。ページの中身が変わったら、番号も確かめます。

## ライセンス

- React の公式文書（`react-*`）: CC BY 4.0。最初の画面の下に、出典とライセンスを出しています。
- SQLite の文書（`pipe.json` の先頭の 1 件）: パブリックドメイン。
- ほかの検索結果は、URL と題名だけを使っています。
