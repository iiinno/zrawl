<!-- 進め方は CONTRIBUTING.md と AGENTS.md にあります。 -->

Closes #

## 変更

<!-- 何を、なぜ変えたか。1 つの PR で扱う主題は 1 つ。 -->

## 試験

<!-- 変更を確かめる試験の名前と、実行したコマンドの終了コード。実行していないものは、そう書く。 -->
- `./scripts/zig-safe build test`:
- `python3 scripts/check_docs.py`:
- その他:

## 確認

- [ ] 取得率を下げていない（測った結果を上に書いた）
- [ ] 失敗は型付きのエラーで返り、成功を装わない
- [ ] コマンドの引数か JSON 出力を変えたなら、README を直した
- [ ] 依存を変えたなら、`NOTICE`、`licenses/`、`SBOM.cdx.json` を直した
- [ ] Cookie、トークン、個人のパスを含まない
