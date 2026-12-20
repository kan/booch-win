# booch-win 開発ガイド

booch-win は Windows 向けの再実行可能な開発環境ブートストラップ／同期基盤。Linux 版
[booch](https://github.com/kan/booch) の対（Bash→PowerShell）。**使い方と API は
[README.md](README.md) を基準にする**。この CLAUDE.md は **booch-win 自体を安全に修正し拡張するための
ルールと tips** に絞る。

背景: dotfiles-win 系スクリプトに混在しがちな汎用処理（winget / sync / bootstrap 等）の
切り出し先。公開物なので、個人固有や業務固有の値と前提を持ち込まない。

---

## 編集前に守る鉄則

1. **冪等性を壊さない**。再実行しても壊れず、無駄に再取得しない作りを保つ。バージョン比較や
   存在チェックで skip する既存パターンに合わせる。
2. **改行は LF、`.ps1` は UTF-8 BOM + LF**。PS5.1 のファイル直実行で日本語が化けないため
   BOM を付ける。CRLF を混ぜない。
   - **例外: `win.ps1` は BOM 無し**。主な起動方法の `irm | iex` では PS5.1 の `irm`
     （Invoke-RestMethod）が UTF-8 BOM を除去せず、先頭 BOM(U+FEFF) が `<#` コメントの
     開始を壊して「予期しない属性」等で起動不能になる。win.ps1 は fetch して評価される
     ので BOM 無し UTF-8+LF にすること（PSScriptAnalyzer の `PSUseBOMForUnicodeEncodedFile`
     は全ファイル一括判定なので settings で除外済み）。lib/bin は dot-source なので BOM 付きのまま。
3. **公開 API は PowerShell の承認済み動詞 + booch-win 名詞**（`Invoke-Winget` /
   `Install-WingetPackages` / `Get-BoochWinLibFile` / `Resolve-BoochWinRoot` など）。公開関数は
   `bin/booch-win.ps1 help <name>` で引ける（ヘッダ + シグネチャをソースから抽出）。関数を
   足すときはファイル冒頭ヘッダの 1 行説明を自己完結にし、help がそのまま API doc になる状態を保つ。
4. **個人固有や業務固有のものを持ち込まない**。トークン、社内ドメイン、**特定の dotfiles リポジトリ名は
   利用側 dotfiles に置く**。booch-win は汎用部分だけを担う。
   - **`kan/dotfiles`（作者個人の dotfiles）を一切書かない**。コード既定値、コメント、ドキュメント、
     テスト、雛形のいずれにも登場させないこと。対象リポジトリは利用者が渡すもの（`win.ps1` なら
     環境変数 `BOOCH_WIN_REPO`）で、既定に埋め込まない。例示が要るときは中立の
     プレースホルダ（`youraccount/dotfiles` / `<owner>/<name>`）を使う。issue 参照も個人 dotfiles
     リポジトリ（`kan/dotfiles#N`）へリンクしない。
5. **コミットとバージョン bump を勝手にやらない**。コミットメッセージは日本語。bump はリリース PR が行うので、
   **リリース PR のマージも bump と同じくユーザーの指示があってから**行う（README「リリース」）。

## 構成

- `win.ps1`: 素の Windows から「dotfiles-win setup が走る状態」までを 1 コマンドで持っていく
  ブートストラップ（`irm | iex`）。**自己完結**（booch-win の lib を source できない前提）で、
  **Windows PowerShell 5.1 互換**に限定する（素の環境に pwsh は無い）。**param ブロックを持たず
  設定は環境変数**（`BOOCH_WIN_REPO`（必須）/ `BOOCH_WIN_DIR` / `BOOCH_WIN_NORUN`）で受ける。PS5.1 の
  `irm|iex` は版によって先頭 `param(...)` を解釈できず、「代入式が無効」等のエラーで止まるため（対象
  repo は鉄則 4 のとおり既定に埋め込まない）。副作用は seam 関数に切り出し、`BOOCH_WIN_NORUN=1` で
  main を抑止して Pester から dot-source 検証する。
- `lib/*.ps1`: 汎用機構。common / winget / sync / cleanup / autoremove / download / doctor / git / go / python /
  rust / npm / textlint がある。github / ghext / codex / claude / font / openvpn / system / keyboard / wsl / store /
  browser / scaffold もここに置く。ほかに取り込み補助の `bootstrap` と help 用の `apidoc` がある。利用側 dotfiles-win のエントリが
  `Get-BoochWinLibFile` の返す一覧を dot-source する。**個人選択（何を入れるか）は持たない**。
  それは利用側の config に置く。
- `bin/booch-win.ps1`: 補助 CLI（`help` / `version` / `scaffold`）。`help` は `lib/apidoc.ps1`、
  `scaffold` は `lib/scaffold.ps1` に委譲。
- `templates/`: 利用側 dotfiles-win の雛形（`scaffold`）。生成物に個人固有値を埋め込まず
  プレースホルダで示す。
- `VERSION`: SemVer 1 行（`version` と git タグ `v<...>` を一致させる）。リリース PR が上げる。
- `scripts/tagpr/`: リリースの処理（kan/tagpr-scripts の git subtree）。`.mjs` だけで `.ps1` を含まないので、
  構文 parse と PSScriptAnalyzer の対象（`win.ps1` / `lib` / `bin`）には入れない。設定はルートの `.tagpr`。

## 動作確認

```powershell
Invoke-Pester -Path ./tests -Output Detailed                 # ユニットテスト（Pester 6 以上）
Invoke-ScriptAnalyzer -Path ./win.ps1 -Settings ./PSScriptAnalyzerSettings.psd1   # 対象ごとに lint
node scripts/tagpr/verify-subtree.mjs                        # scripts/tagpr/ と tagpr.yml の SHA の一致（HEAD を見るので commit 後に回す）
```

- ネットワーク / winget / gh / git を伴う処理は seam に切り出し、スタブで分岐を純粋に検証する。
- 実 winget、実認証、実 clone までの実地スモークは使い捨ての near-clean な Windows で行う
  （`tests/sandbox/manual-smoke.md`）。ホスト型 CI では不可能なので、手動のスモークの結果を基準にする。

## CI のワークフロー

- **ワークフローの actions は `.github/workflows/actions.lock`（workflow lockfile）で commit に固定し、
  Dependabot が追従する**（`.github/dependabot.yml`、github-actions エコシステム）。lockfile の生成と更新は
  GitHub CLI の拡張 `gh actions-lock`（`gh extension install github/gh-actions-lock`）で行い、**手で編集しない**。
  - **`uses:` には SHA を書かず、完全な版のタグ（`@v7.0.1`）で書く**。commit の SHA は lockfile が持つ。
    SHA や可動タグ（`@v5`）で書いても、`gh actions-lock` が生成時に完全な版のタグへ書き換える（`@v5` なら
    v5 系の最新に固定されるので、上げたい版があれば先に `uses:` を書き換えてから流す）。
    **例外は `tagpr.yml` / `tagpr-label.yml` の `uses: kan/tagpr-scripts/...@<SHA>`**。別の repo の reusable
    workflow を呼ぶ行は lockfile では固定されない（`actions.lock` では `[]`）ので、commit の SHA で書く。
    タグへ書き換えない（下記「scripts/tagpr の更新」）。
  - **`uses:` を足す・消す・変える、またはワークフローを足したら `gh actions-lock` を流し直し、lockfile も
    同じコミットに入れる**。載っていない参照があると、そのワークフローはジョブが始まる前に startup_failure で
    止まる。コミット前の確認は `gh actions-lock --verify`（書き込まずに検査する。ネットワークに出る）。CI でも
    `verify-lockfile.yml` が PR と main への push のたびに同じ検査を回す（拡張の版は `--pin` で固定してあり、
    Dependabot は上げない。lockfile の形式が上がって落ちたら、手元の拡張と同じ版に上げる）。
  - 版の更新は Dependabot が lockfile ごと PR で運ぶ（github-actions の更新 PR が該当エントリも作り直す）。
  - `kan/tagpr-scripts*` は Dependabot の `ignore` に入れてある。`tagpr.yml` / `tagpr-label.yml` の SHA は
    subtree と同じ PR でだけ上げるため（下記「scripts/tagpr の更新」）。
- `ci.yml` の `lint-and-test`（PowerShell の解析と Pester）は `windows-latest` で動かす。OS に依存しない検査
  （`ci.yml` の `tagpr-subtree` と `release.yml` は git と Node、`verify-lockfile.yml` は gh の拡張）は
  `ubuntu-latest` でよい。

## 変更の入れ方（PR 運用）

**変更は main へ直接 push せず、ブランチを切って PR で入れる**（ルートに `.tagpr` がある）。
tagpr はマージされた PR からリリース PR を組み立てるので、main へ直接 push した変更はリリースの
組み立てから漏れる。ブランチの push、PR の作成、マージはユーザーの承認を得てから行う。

- **利用者に届く変更は、その PR で `CHANGELOG.md` の `## [Unreleased]` に行を足す**。この節が
  そのまま Release の本文になる。節の中は小見出し（`### Added` / `### Changed` / `### Fixed` など）で
  分ける。書式の制約は tagpr-scripts の README「What the CHANGELOG has to look like」を基準にする
  （節の中のリンクはインラインで書く、参照リンクを使わない、`[Unreleased]` の compare リンクを置かない、など）。
- **機能の追加（minor を上げる変更）は、その PR に `enhancement` ラベルを付ける**
  （`.tagpr` の `minorLabels`）。付けなければ tagpr は patch を提案する。
- **`VERSION` と CHANGELOG の版の節は手で書かない**。リリース PR で tagpr と
  `scripts/tagpr/release-prepare.mjs` が書く。

## scripts/tagpr の更新

- **`scripts/tagpr/` を手で編集しない**。変更は kan/tagpr-scripts で行い、`git subtree pull -S` で
  取り込む。手順は tagpr-scripts の README「Changing it」を基準にする。
- **取り込んだ PR で、`tagpr.yml` と `tagpr-label.yml` の `uses: kan/tagpr-scripts/...@<SHA>` を
  取り込んだ commit へ上げる**。CI の `tagpr-subtree` ジョブ（`verify-subtree.mjs`）が食い違いで落ちる。
  Dependabot はこの行を上げない（`dependabot.yml` の `ignore`）。
- **subtree を取り込んだ PR はマージコミットでマージする（squash しない）**。理由は tagpr-scripts の README「Changing it」。

## ドキュメントの保守

API、構成、前提を変えたら **README.md も更新する**。使い方は README、拡張ルールは
本ファイルにだけ書く（重複させない）。
