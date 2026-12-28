# Zrawl

![Zrawl: URL を渡すと、本文が返る](docs/assets/zrawl-readme-ja.png)

[English](README.md) · [公式サイト](https://iiinno.github.io/zrawl/) · [動画（31 秒）](https://iiinno.github.io/zrawl/film/film-ja.mp4)

Zrawl は URL を Markdown、テキスト、JSON にするコマンドです。Zig で書いた実行ファイルで、Linux、macOS、Windows で動きます。ほとんどのページはブラウザなしで読め、メモリは数 MiB で済みます。

> 見つけるのは [ZigXNG](https://github.com/iiinno/zigxng)、読むのは Zrawl。

- **渡したものを読みます。** Web ページのほか、PDF、Word、Excel、PowerPoint、X と Bluesky の投稿、Reddit、YouTube、Stack Exchange を、ログインも API キーもほかの道具もなしで読みます。
- **Chrome は要るときだけ起動します。** 40 ページの測定で Chrome を使ったのは 3 ページでした。1 ページの時間の中央値は 0.47 秒、メモリの中央値は 5.2 MiB です。
- **失敗を成功と言いません。** 確認画面や空の本文は、`blocked` や `thin` のような種類の付いた失敗として返します。
- **要るところだけを返します。** `--query`、`--outline`、`--section`、`--select` で、人や AI エージェントに渡す前にページを絞れます。

## 読み方の順番

次の 5 段を上から試し、本文がそろった段で止まります。

| 段 | すること | Chrome |
|---|---|---|
| 1. 公開 API | X や Reddit など、知っているサイトを公開の窓口から読む | 使わない |
| 2. HTTP | ブラウザに近い TLS と HTTP/2 で取る。埋め込みのデータ、PDF、Office の文書も読む | 使わない |
| 3. JavaScript | ページのスクリプトを、組み込みの QuickJS-NG で動かす。上限は 64 MiB、500 ミリ秒、通信 8 件 | 使わない |
| 4. ブラウザ | 画面のない Chrome で開く | 使う |
| 5. 画面付きのブラウザ | 画面のないモードを使わずに Chrome で開く。窓は手元の画面に出ない | 使う |

## 測った結果

2026-12-27 に 1 台の Linux で測りました。メモリは Chrome を含む最大の値です。条件、すべての表、届かなかった目標は [docs/STATUS.md](docs/STATUS.md) にあります。

| 試したこと | 結果 |
|---|---|
| ふだん使う 40 ページを 1 件ずつ | 38 件を読み、2 件は種類の付いた失敗。偽の成功は 0 件。Chrome は 3 ページ。メモリの最大は 454 MiB |
| 100 件の URL を `--stdin` で一度に | 96 件を読み、4 件は種類の付いた失敗。偽の成功は 0 件。50.6 秒、メモリの最大は 436 MiB |
| 実際の PDF 35 件 | 34 件を読んだ。偽の成功は 0 件 |

本文の抽出は第三者のデータ 2 つで採点しました。

| データ | ページ | Zrawl の F1 | 比べた中で次に高い値 |
|---|---:|---:|---|
| article-extraction-benchmark | 181 | 0.9778 | 0.9739（rs_trafilatura） |
| WCXB の test | 511 | 0.8982、偽の成功は 0 件 | 0.893（rs-trafilatura） |
| WCXB の dev | 1,497 | 0.8823、偽の成功は 20 件 | 0.859（rs-trafilatura） |

WCXB の rs-trafilatura の値は、データの README にあるものです。こちらでは測り直していません。

## 使い始める

[リリースのページ](https://github.com/iiinno/zrawl/releases/latest)から、使う OS のファイルを落とします。

| OS | ファイル |
|---|---|
| Linux x86_64、glibc 2.17 以降 | `zrawl-v0.1.1-linux-x86_64.tar.gz` |
| macOS 13 以降、Apple シリコン | `zrawl-v0.1.1-macos-arm64.tar.gz` |
| macOS 13 以降、Intel | `zrawl-v0.1.1-macos-x86_64.tar.gz` |
| Windows 10 以降、x86_64 | `zrawl-v0.1.1-windows-x86_64.zip` |

Linux と macOS では、次のように使います。

```sh
tar xzf zrawl-v0.1.1-linux-x86_64.tar.gz
./zrawl-v0.1.1-linux-x86_64/zrawl auto https://example.com/
```

Windows では zip を展開し、`zrawl.exe` と `libcurl-impersonate.dll` を同じフォルダに置いたまま使います。ファイルのハッシュは、リリースのページの `SHA256SUMS` にあります。

実行ファイルに署名はありません。ブラウザで落としたものを macOS が開かせないときは、`xattr -d com.apple.quarantine zrawl` を実行してください。Windows では、初めて動かすときに確認が出ることがあります。

ブラウザの要るページでは、入っている Chrome、Chromium、Brave、Edge のどれかを使います。ほかのページには何も要りません。

macOS と Windows では、裏で Chrome を共有しません。ブラウザの要るコマンドは、毎回 Chrome を起動します。速さと取得率を測ったのは Linux だけです。

### ソースから組む

Linux x86_64 と arm64（aarch64）では、次のものが要ります。

- Zig 0.17.1（`~/.local/bin/zig` に置くか、場所を `ZIG_BIN` で渡す）
- `git`、`curl`、`cmake`、`make`、`cc`、`ninja`、`perl`、`patch`、`unzip`、`bzip2`、`openssl`、`flock`、`nm`、`objcopy`

```sh
./scripts/fetch-zig-deps.sh --build-no-idn2
./scripts/zig-safe build -Doptimize=ReleaseFast
./zig-out/bin/zrawl auto https://example.com/
```

最初のコマンドは版を固定した C ライブラリを `~/.cache/zrawl-zig-deps` に作ります。リリース版は glibc 2.17 以降で動きます。

macOS と Windows では、`./scripts/fetch-zig-deps.sh` と `zig build -Doptimize=ReleaseFast` で組めます。Zig 0.17.1、`git`、`curl`、`openssl` のほかに、macOS では Xcode のコマンドラインツール、Windows では Git Bash が要ります。

## 例

```sh
zrawl auto https://example.com/                       # Markdown
zrawl auto https://example.com/ --json                # 題名、日付、著者なども付ける
zrawl auto https://example.com/report.pdf             # PDF や Office の文書
zrawl auto https://example.com/ --outline             # 見出しの番号と文字数
zrawl auto https://example.com/ --section 2,4-6       # 番号か、見出しの文字で選ぶ
zrawl auto https://example.com/ --query "料金"         # 関係する段落と表の行だけ
zrawl auto https://example.com/ --tables              # 表だけ
zrawl auto saved.html notes.pdf                       # 手元のファイル
zrawl map https://example.com/ --limit 500            # サイトの URL を集める

# 検索して、そのページを読む
zigxng search "確定申告 医療費控除" --max-results 4 --urls-only \
  | zrawl auto --stdin --public-only --query "控除額の計算"
```

検索結果やほかのページから来た URL を読むときは、`--public-only` を付けてください。手元のネットワークへの接続を断ります。

終了コードで、失敗の種類が分かります。

| 終了コード | 意味 |
|---|---|
| 0 | 成功 |
| 1 | ページがないか、読めない。まとめて取ったときは、失敗が 1 件以上ある |
| 2 | 引数か URL の誤り |
| 3 | 時間切れ、混雑、通信の失敗。後でやり直せる |
| 4 | 確認画面、同意画面、サイトによる拒否 |
| 5 | ログインが要る |
| 6 | 本文がほとんどないか、`--section`、`--tables`、`--select` に合うものがない |

オプションの一覧は `zrawl auto --help`（日本語）か [README.md](README.md#options)（英語）で見られます。

## 知っておいてほしいこと

- **読めないページがあります。** 断られたら、Firefox と iPhone の Safari の名乗りで聞き直し、それでも駄目なら Chrome で開きます。CAPTCHA を機械で解くことはしません。残ったページは `blocked` になります。`--archive-fallback` を付けると公開されている写しを読み、`--by-hand` を付けると窓が開いて、確認画面を自分で通せます。`--alternate` を付けると、Chrome を起動する前に、AMP のページや archive.ph の写しなどを 2 つまで試します。このとき URL を archive.ph と Google 翻訳に送ることがあります。
- **X と Reddit は外のサービスに頼っています。** X は第三者の中継 API、Reddit はリンクのプレビュー用の応答から読みます。相手が変わると読めなくなります。X の検索と Reddit の検索は、ログインが要るので読めません。
- **長いスレッドは途中までです。** 返信やコメントを全部載せていないときは、載せた件数を本文の終わりに書きます。
- **重いページは Chrome のメモリを多く使います。** 1 ページで 512 MiB を超えることがあります。

ほかの制約は [README.md](README.md#known-limits) に、守っているものと脆弱性の報告の仕方は [SECURITY.md](SECURITY.md) にあります。

## 文書とライセンス

設計の文書は [docs/README.md](docs/README.md) から、変更の出し方は [CONTRIBUTING.md](CONTRIBUTING.md) から読めます。

ライセンスは [BSD 3-Clause](LICENSE) です。GPL と LGPL のコードは含みません。リンクしているライブラリは [NOTICE](NOTICE) にあります。
