# docs の案内

作業を始める前に [PRINCIPLES.md](PRINCIPLES.md)、[STATUS.md](STATUS.md) の順に読みます。設計や方針を変えるとき、所有者に判断を求めるときは、先に [DECISIONS.md](DECISIONS.md) を主題で検索します。決まっていることを聞き直さないためです。

## 今の姿を書いた文書

コードや決定を変えたら、同じ変更で直します。

| 文書 | 内容 | 直すとき |
|---|---|---|
| [PRINCIPLES.md](PRINCIPLES.md) | 設計の原則と、所有者が決めたこと | 所有者の決定が変わったとき |
| [STATUS.md](STATUS.md) | 構成、測定、残っている課題 | 既定の構成を変えたとき、測り直したとき |
| [DECISIONS.md](DECISIONS.md) | 決定の記録。後ろに追記する | 決定をしたとき |

使い方、ビルドの手順、既知の制約は、ルートの [README.md](../README.md) にあります。変更の進め方は [CONTRIBUTING.md](../CONTRIBUTING.md)、守っているものと脆弱性の報告は [SECURITY.md](../SECURITY.md)、版ごとの変更は [CHANGELOG.md](../CHANGELOG.md) にあります。どれも英語で書き、コマンドの引数、出力、保護の仕組みを変えたら同じ変更で直します。

## 記録

[DECISIONS.md](DECISIONS.md) と [CHANGELOG.md](../CHANGELOG.md) は記録です。前の項目は当時の事実なので書き換えず、追記します。日付や版のついた報告、終わった計画、当時の測定結果は、このリポジトリに入れません。

## 機械で確かめること

`python3 scripts/check_docs.py` は次の 5 つを調べます。

- 今の姿を書いた文書のリンクと、文中に書いたファイルの場所が実在すること。
- `docs/` の直下の文書が、この案内に載っていること。
- 文書に書いた `zrawl <コマンド>` が `src/cli.zig` にあること。
- [retired.toml](retired.toml) に載せた、使うのをやめたものの名前が、コードや文書に残っていないこと。旧 Rust 版の製品名と Cargo の手順も含みます。
- 個人の PC やサーバーの記述が混ざっていないこと。

何かをやめると決めたら、消す変更で `retired.toml` に名前を足します。同じファイルの `legacy` には、直すまで検査から外すファイルを書きます。いまは空で、空に保ちます。
