# Zrawl

![Zrawl: URL を渡すと、本文が返る](docs/assets/zrawl-readme-ja.png)

[English](README.md) · [公式サイト](https://iiinno.github.io/zrawl/) · [動画（31 秒）](https://iiinno.github.io/zrawl/film/film-ja.mp4)

Zrawl は URL から本文を抽出し、Markdown・テキスト・JSON で出力するコマンドラインツールです。Zig 製で Linux・macOS・Windows に対応し、ほとんどのページをブラウザなし・数 MiB のメモリで取得できます。

> 検索は [ZigXNG](https://github.com/iiinno/zigxng)、本文の取得は Zrawl に任せられます。

## 何ができるか

- **多様なページと文書に対応します。** Web ページに加え、PDF・Word・Excel・PowerPoint、X・Bluesky の投稿、Reddit、YouTube、Stack Exchange を、ログインや API キー、外部ツールなしで取得できます。
- **Chrome は必要なときだけ起動します。** 40 ページの計測で Chrome を起動したのは 3 ページのみで、1 ページあたりの処理時間の中央値は 0.47 秒、メモリ使用量の中央値は 5.2 MiB です。
- **失敗を成功として扱いません。** Bot 確認画面や空の本文は、`blocked` や `thin` などの種別付きエラーとして返します。
- **必要な箇所だけを取り出せます。** `--query`、`--outline`、`--section`、`--select` で、人や AI エージェントへ渡す前に本文を絞り込めます。

## 導入方法

[リリースページ](https://github.com/iiinno/zrawl/releases/latest)から、お使いの OS 向けアーカイブをダウンロードします。

| OS | ファイル |
|---|---|
| Linux x86_64（glibc 2.17 以降） | `zrawl-v0.1.1-linux-x86_64.tar.gz` |
| macOS 13 以降（Apple Silicon） | `zrawl-v0.1.1-macos-arm64.tar.gz` |
| macOS 13 以降（Intel） | `zrawl-v0.1.1-macos-x86_64.tar.gz` |
| Windows 10 以降（x86_64） | `zrawl-v0.1.1-windows-x86_64.zip` |

Linux と macOS では次のように展開して実行します。

```sh
tar xzf zrawl-v0.1.1-linux-x86_64.tar.gz
./zrawl-v0.1.1-linux-x86_64/zrawl auto https://example.com/
```

Windows では ZIP を展開し、`zrawl.exe` と `libcurl-impersonate.dll` を同じフォルダに置いたまま実行します。チェックサムはリリースページの `SHA256SUMS` に記載しています。

実行ファイルは未署名です。ブラウザからダウンロードしたファイルを macOS が開けない場合は `xattr -d com.apple.quarantine zrawl` を実行してください。Windows では初回実行時に確認ダイアログが表示されることがあります。

ブラウザが必要なページでは、インストール済みの Chrome、Chromium、Brave、Edge のいずれかを使います。それ以外のページに追加の依存はありません。

macOS と Windows ではバックグラウンドの共有 Chrome を使わないため、ブラウザが必要なコマンドごとに Chrome を起動します。処理速度と取得率の計測は Linux のみで行っています。

### ソースからビルドする

Linux x86_64 では次が必要です。

- Zig 0.17.1（`~/.local/bin/zig` に配置するか、`ZIG_BIN` でパスを指定）
- `git`、`curl`、`cmake`、`make`、`cc`、`ninja`、`perl`、`patch`、`unzip`、`bzip2`、`openssl`、`flock`、`nm`、`objcopy`

```sh
./scripts/fetch-zig-deps.sh --build-no-idn2
./scripts/zig-safe build -Doptimize=ReleaseFast
./zig-out/bin/zrawl auto https://example.com/
```

最初のコマンドでバージョンを固定した C ライブラリを `~/.cache/zrawl-zig-deps` に構築します。リリースバイナリは glibc 2.17 以降で動作します。

macOS と Windows では `./scripts/fetch-zig-deps.sh` と `zig build -Doptimize=ReleaseFast` でビルドできます。Zig 0.17.1、`git`、`curl`、`openssl` に加え、macOS では Xcode Command Line Tools、Windows では Git Bash が必要です。

## 使用方法

```sh
zrawl auto https://example.com/                       # Markdown で出力
zrawl auto https://example.com/ --json                # タイトル・日付・著者などのメタデータ付き JSON
zrawl auto https://example.com/report.pdf             # PDF や Office 文書を変換
zrawl auto https://example.com/ --outline             # 見出し番号と文字数の一覧
zrawl auto https://example.com/ --section 2,4-6       # 番号や見出しテキストで抽出
zrawl auto https://example.com/ --query "料金"         # 関連する段落と表の行だけ抽出
zrawl auto https://example.com/ --tables              # 表だけ抽出
zrawl auto saved.html notes.pdf                       # ローカルファイルを変換
zrawl map https://example.com/ --limit 500            # サイトの URL を収集

# 検索結果から本文を取得
zigxng search "確定申告 医療費控除" --max-results 4 --urls-only \
  | zrawl auto --stdin --public-only --query "控除額の計算"
```

検索結果や外部ページから得た URL を取得するときは `--public-only` を付けてください。プライベートネットワークへの接続を遮断します。

終了コードで結果とエラー種別を判別できます。

| 終了コード | 意味 |
|---|---|
| 0 | 成功 |
| 1 | ページが存在しない、または取得できない（一括取得時は失敗が 1 件以上） |
| 2 | 引数または URL の誤り |
| 3 | タイムアウト、混雑、通信エラー（後で再試行可能） |
| 4 | Bot 確認画面、同意画面、サイト側による拒否 |
| 5 | ログインが必要 |
| 6 | 本文がほとんどない、または `--section`・`--tables`・`--select` に一致しない |

オプション一覧は `zrawl auto --help`（日本語）または [README.md](README.md#options)（英語）で確認できます。

## 仕組み

次の 5 段階を上から順に試し、本文がそろった段階で停止します。

| 段階 | 処理内容 | Chrome |
|---|---|---|
| 1. 公開API | X や Reddit など対応サイトの公開APIから取得する | 使わない |
| 2. HTTP | ブラウザに近い TLS・HTTP/2 接続で取得する。埋め込みデータ、PDF、Office 文書も解析する | 使わない |
| 3. JavaScript | 組み込みの QuickJS-NG でページのスクリプトを実行する（上限 64 MiB、500 ミリ秒、通信 8 件） | 使わない |
| 4. ブラウザ | ヘッドレス Chrome で開く | 使う |
| 5. 画面付きブラウザ | ヘッドレスモードを使わずに Chrome で開く（ウィンドウは手元の画面に表示しない） | 使う |

### 計測結果

2026-12-27 に Linux 環境（1 台）で計測した結果です。メモリは Chrome を含むプロセス全体の最大値です。計測条件、全データ、未達の目標は [docs/STATUS.md](docs/STATUS.md) にまとめています。

| 計測内容 | 結果 |
|---|---|
| 日常的に使う 40 ページを 1 件ずつ取得 | 38 件成功、2 件は種別付きエラー、偽の成功は 0 件。Chrome 起動は 3 ページ、最大メモリ 454 MiB |
| 100 件の URL を `--stdin` で一括取得 | 96 件成功、4 件は種別付きエラー、偽の成功は 0 件。所要時間 50.6 秒、最大メモリ 436 MiB |
| 実際の PDF 35 件 | 34 件成功、偽の成功は 0 件 |

本文抽出の精度は、第三者のデータセット 2 種で評価しています。

| データセット | ページ数 | Zrawl の F1 | 比較対象の中で次に高い値 |
|---|---:|---:|---|
| article-extraction-benchmark | 181 | 0.9778 | 0.9739（rs_trafilatura） |
| WCXB（test） | 511 | 0.8982（偽の成功 0 件） | 0.893（rs-trafilatura） |
| WCXB（dev） | 1,497 | 0.8823（偽の成功 20 件） | 0.859（rs-trafilatura） |

WCXB の rs-trafilatura の値はデータセットの README に記載された数値であり、こちらでの再計測は行っていません。

### 注意事項と制限

- **取得できないページがあります。** 拒否された場合は Firefox と iPhone 版 Safari の User-Agent で再試行し、それでも失敗すれば Chrome で開きます。CAPTCHA の自動突破は行いません。最後まで拒否されたページは `blocked` を返します。`--archive-fallback` を付けると公開アーカイブから取得し、`--by-hand` を付けるとブラウザのウィンドウが開いて手動で確認画面を通過できます。`--alternate` を付けると Chrome を起動する前に AMP ページや archive.ph のスナップショットなどを最大 2 件試します。このとき対象 URL を archive.ph や Google 翻訳へ送信することがあります。
- **X と Reddit は外部サービスに依存しています。** X は第三者の中継 API、Reddit はリンクプレビュー用の応答から取得するため、相手側の仕様変更で取得できなくなることがあります。X 検索と Reddit 検索はログインが必要なため対応していません。
- **長いスレッドは途中で打ち切られます。** 返信やコメントを全件取得できなかった場合は、取得した件数を本文の末尾に明記します。
- **重いページでは Chrome のメモリ使用量が増えます。** 1 ページで 512 MiB を超えることがあります。

そのほかの制限は [README.md](README.md#known-limits) に、セキュリティ方針と脆弱性の報告方法は [SECURITY.md](SECURITY.md) に記載しています。

## ライセンス

設計ドキュメントは [docs/README.md](docs/README.md)、コントリビュート手順は [CONTRIBUTING.md](CONTRIBUTING.md) を参照してください。

ライセンスは [BSD 3-Clause](LICENSE) です。GPL・LGPL のコードは含みません。リンクしているライブラリの一覧は [NOTICE](NOTICE) に記載しています。
