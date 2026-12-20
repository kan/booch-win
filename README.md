# booch-win

Windows 開発環境のブートストラップを担う公開リポジトリ。

現在の役割は次の 2 つです。

1. **ワンライナー bootstrap（`win.ps1`）のホスト**: 素の Windows から private な dotfiles を入れて `dotfiles-win setup` が走る状態までを 1 コマンドで持っていく。
2. **dotfiles-win 汎用ライブラリ（`lib/*.ps1`）のホスト**: winget / sync / doctor / GitHub release / 各種ツール導入など、個人設定に依存しない PowerShell 実装を提供する。

> Linux 側の [booch](https://github.com/kan/booch)（Bash 製、WSL2 / Ubuntu 向け）の Windows 版に
> あたる位置づけ。ただし booch とは別実装（PowerShell / winget ベース）で、コードは共有せず
> **規約（責務分離、doctor 出力、result 語彙）だけを共有**する。

## 使い方（ワンライナー）

git すら入っていない素の Windows で、PowerShell（管理者不要）から。対象の dotfiles
リポジトリ（`owner/name`）は環境変数 `BOOCH_WIN_REPO` で渡す（`irm | iex` は引数を
渡せないため env を使う。booch-win は汎用ツールなので特定リポジトリを既定に持たない）:

```powershell
$env:BOOCH_WIN_REPO = 'youraccount/dotfiles'
irm https://raw.githubusercontent.com/kan/booch-win/main/win.ps1 | iex
```

これだけで次が順に走る:

1. `winget`（App Installer）の確認。無ければ App Installer の登録を試し、それでも無ければ y/N を聞いて
   公式の手順（PowerShell Gallery の `Microsoft.WinGet.Client` を現在のユーザーに入れ、
   `Repair-WinGetPackageManager` を実行する）で導入する。断るか導入できなければ、手で入れる方法を示して止まる
2. `git` / `gh`（GitHub CLI）を winget で導入（無い場合のみ＝冪等）
3. 現セッションの PATH を再解決して `git` / `gh` を即利用可能にする
4. `gh auth login`（ブラウザ/デバイスフロー）で GitHub 認証
5. private な dotfiles を clone（既存なら pull）
6. `setup-win/dotfiles-win.ps1 setup` へ委譲（winget パッケージの導入、設定の同期、UAC 昇格は dotfiles-win 本体が行う）

### 設定（環境変数）

設定はすべて環境変数で渡す。win.ps1 は **param ブロックを持たない**。Windows PowerShell 5.1 の
`irm | iex`（文字列を Invoke-Expression で評価）は、版によって先頭の `param(...)` を解釈できず
「代入式が無効」等のパースエラーになる。env だけで動かせば、版に関係なく 5.1 で起動できる。

```powershell
$env:BOOCH_WIN_REPO = 'youraccount/dotfiles'   # 必須
$env:BOOCH_WIN_DIR  = 'C:\path\to\dotfiles'    # 任意（既定は %USERPROFILE%\dotfiles）
irm https://raw.githubusercontent.com/kan/booch-win/main/win.ps1 | iex
```

| 環境変数 | 既定 | 説明 |
|---|---|---|
| `BOOCH_WIN_REPO` | （なし） | clone 対象リポジトリ（`owner/name`）。未指定ならエラー終了 |
| `BOOCH_WIN_DIR`  | `$HOME\dotfiles` | dotfiles の clone 先 |
| `BOOCH_WIN_NORUN` | （なし） | `1` で main を実行せず関数だけ読み込む（テスト用） |

## 設計上の注意

- **Windows PowerShell 5.1 互換で書く**。素の Windows には `pwsh` が入っていないので、bootstrap は
  5.1 で動く構文に限定する（`pwsh` は dotfiles-win 側が winget で導入する）。
- **`irm | iex` は ExecutionPolicy を変更せず動く**（ファイル実行ではないため）。
- 各ステップを冪等にする。「無ければ入れる / 既存なら pull」なので、再実行しても同じ状態に収束する。

## `lib/` の位置づけ

`lib/*.ps1` は dotfiles-win から dot-source される汎用処理です。

- `common.ps1`: 出力ヘルパーと共通ユーティリティ
- `sync.ps1`: repo ↔ 配備先の同期エンジン（`Mode = 'Deploy'` を付けたペアは片方向）。配置先が symlink や
  junction を通って repo の中を指すときは、repo の別のファイルを上書きしないよう、書かずに警告する
  （`Update-DotfilesWinBin` と `Update-CodexConfig` も同じ）。doctor で
  同じ状態を表示するには `Test-PathLinkedIntoRepo -Path <配置先> -RepoDir <repo>` を、行き着く先を出すには
  `Resolve-LinkedPath` を使える。一方向に配る `Copy-FilesIfChanged` は、`-DotfilesDir` を省略すると、配布元を
  含む git repo を対象に判定する
- `cleanup.ps1`: 一時ファイル / ツールキャッシュ / WSL と Tauri の掃除、WSL vhdx の compact、
  放置された git worktree の prune
- `git.ps1`: 複数 git repo の一括 ff-only pull（許可ブランチ外の repo と dirty な repo は触らない）
- `autoremove.ps1`: 宣言から外れた Claude プラグイン / marketplace / codex skill の掃除
  （`-ClaudeConfigDirs` に複数の config dir を渡せば、アカウントごとに走査する）
- `winget.ps1`: winget 呼び出し、PATH 操作（`Add-UserPathEntry` / `Remove-PathEntry`）、導入判定、追跡外監査、設定 (settings.json) のキー単位更新
- `doctor.ps1`: doctor 表示フレーム（ツール一覧 / ディスク空き / WSL vhdx サイズ）
- `download.ps1` / `github.ps1`: ダウンロードと GitHub Releases の取得
- `ghext.ps1`: gh（GitHub CLI）の拡張の導入と診断。`Install-GhExtensions -Repos <owner/repo>...` が、未導入なら
  入れ、導入済みなら最新へ上げる。使うのは `gh extension install --force` で、`--pin` で入れた拡張も上げる。
  `--force` なしの `gh extension upgrade` は、pin 付きを終了コード 0 のまま飛ばす。gh が github.com で未認証なら
  案内だけ出して飛ばす。doctor 向けの `Get-GhExtensionDoctorTools` は、拡張ごとに `Show-ToolList` へ渡せる項目を
  返す。項目は現在版、最新版、`gh extension list` に載っているかの判定を持つ。最新版は認証済みの gh で引き、
  引けなければ REST に戻す。版を比べられるのはリリースを持つ binary 拡張だけ。一覧から外した拡張は消さない
- `doctor.ps1` の `Show-ToolList` に渡す項目は、任意キー `Installed` を持てる。値は bool か、bool を返す scriptblock。
  持っていれば、PATH と winget の ID ではなくその値で導入を判定する。gh の拡張のように、PATH の実行ファイルでは
  導入を表せないもの用。scriptblock が例外を出したら未導入とみなす
- `go.ps1` / `rust.ps1` / `npm.ps1` / `textlint.ps1`: 言語ツール導入。Go 本体は winget を経由せず、
  go.dev の配布一覧にある zip をユーザー領域へ展開して入れる（`Install-Go [-InstallDir <dir>]`、既定は
  `%LOCALAPPDATA%\Programs\Go`）。winget の `GoLang.Go` は go.dev の MSI を指すだけで、掲載が検証待ちで
  遅れることがあるため。MSI を使わないのは、約 1.6 万ファイルを 1 つずつ処理するのでパッチ版の更新に
  10 分以上かかるため（zip の展開と差し替えなら 30 秒ほど）。未導入なら最新の安定版を入れ、導入済みなら
  古いときだけ差し替える。zip は配布一覧の SHA256 と照合してから一時フォルダへ展開し、差し替えに失敗したら
  既存の導入を元に戻す（戻すこともできなければ、旧版を退避先 `.<leaf>-old-*` に残し、次の実行が戻す）。
  管理者権限は要らない。`<InstallDir>\bin` と `go install` の出力先（GOBIN か GOPATH\bin）はユーザーの PATH へ
  足す（MSI は削除時に GOPATH\bin も PATH から消すため）。MSI で入れた Go（winget の `GoLang.Go` を含む）が
  残っていれば zip の導入後に削除する（削除だけは管理者権限が要る。権限が無い回は警告だけ出す。Machine の
  PATH が先に引かれるので、残すと古い go が使われ続ける）。MSI 以外の経路（scoop など）で入った go が PATH に
  あるなら、二重に入れないよう何もしない。利用側は `GoLang.Go` を winget の一覧から外す（残すと管理が二重になる）。
  doctor の更新有無表示には `Get-GoInstalledVersion` / `Get-GoLatestVersion` を、MSI 版の残存の確認には
  `Get-GoMsiProduct` を使える
- `python.ps1`: Python 本体を Python Install Manager（`pymanager`）で入れる（`Install-Python -Version <X.Y>
  [-RemoveLegacy]`）。Install Manager 自体は利用側が winget（`Python.PythonInstallManager`）で入れる。
  従来のインストーラー（winget の `Python.Python.3.X`）は 3.14 から非推奨で、3.16 以降は作られないため（PEP 773）。
  版は X.Y で固定し、未導入なら `pymanager install`、導入済みなら `pymanager install --update` でパッチ版だけを
  追う。pymanager の質問（global shortcuts の PATH への追加など）には標準入力から `n` を答えて、すべて断る。
  `-RemoveLegacy` を付けると、その版が Install Manager で入ったことを確かめた後にだけ、従来のインストーラーで
  入れた Python を撤去する（系列を問わずすべて。従来の版を残したいなら付けない）。bundle は登録にある exe へ `/uninstall /quiet` を渡して消す（winget は Install
  Manager の登録も `Python.Python.3.X` に対応付けるので、ID では消さない）。bundle を消しても残る空の
  インストール先と PATH の登録（全ユーザー向けならシステムの PATH）は、ファイルが残っていなければ片付ける。legacy launcher（MSI の
  `Python Launcher`、`C:\Windows\py.exe`）は bundle がすべて消えた後に消す。全ユーザー向けの bundle と
  launcher の削除は管理者権限が要り、権限が無い回は警告だけ出す。doctor 向けに `Get-PythonManagedRuntime`（版と
  インストール先）/ `Get-PythonLegacyBundle` / `Get-PythonLegacyLauncher` を使える（後の 2 つは
  `Get-PythonUninstallEntry` の結果を `-Entries` で受け取れば、レジストリの走査を 1 回で済ませられる）。MSI の削除は
  `lib/system.ps1` の `Invoke-MsiUninstall` を go と共有する
- `codex.ps1` / `claude.ps1`: AI 開発ツールの導入と設定補助。Codex CLI は公式インストーラー
  （`install.ps1`）を子プロセスで実行して入れる（`Install-Codex [-Version <x.y.z>]`）。`install.ps1` は入れる版の
  タグ（`rust-v<版>`）の GitHub Releases の資産から取り、Releases API の digest（`Get-GitHubReleaseAssetDigest`）で
  照合してから実行する。digest を取れないとき、資産に digest が無いとき、一致しないときは実行せずに止まる
  （転送中の改ざんは検出できるが、上流のアカウント侵害は検出できない）。そのため、`install.ps1` を資産に持たない、
  または digest の付いていない古い版は入れられない。パッケージはインストーラーがリリースの
  SHA256 で照合する。codex.exe 単体では
  付随する実行ファイルが揃わず動かないため。見える bin dir はインストーラーの既定
  （`%LOCALAPPDATA%\Programs\OpenAI\Codex\bin`。`CODEX_INSTALL_DIR` で変更可）で、以前の版が置いた
  `~\.local\bin\codex.exe` は導入の成功後に削除する（再試行用に `Clear-LegacyCodexBinary` を単独でも呼べる）。
  `-Version` を省略するとインストーラーの latest になり、GitHub の最新タグとずれることがあるので、
  `Get-CodexLatestVersion` と比べてから入れるなら、その版を渡す（省略したときも、`install.ps1` 自体は
  GitHub の最新タグのものを取る）。
  更新も同じインストーラーで行い、current と直前の版より古い版は削除する（`install.ps1` は古い版を消さない）。
  共有デーモン（app-server）は自分用の codex で動くので、CLI を更新しても古い版のまま残る。
  `Sync-CodexDaemon` は、CLI とデーモンの版がずれていれば y/N を聞いて `codex app-server daemon update`
  で入れ替える（版だけを見るなら `Get-CodexDaemonVersion`）。昇格中は入れ替えない（デーモンが
  管理者権限で動くため）ので、昇格した子で setup するなら非昇格の親から呼ぶ。claude CLI は必ず
  `Get-ClaudeCommand`（実体解決）経由で呼ぶ（同名の関数やエイリアスが先に解決されるのを避けるため）。
  config dir（= アカウント）の切り替えは `Set-ClaudeConfigDir` / `Invoke-WithClaudeConfigDir`
- `font.ps1` / `openvpn.ps1` / `system.ps1`: Windows 環境補助
- `keyboard.ps1`: キーボード remap（Scancode Map）と入力方式（TSF）の設定、TIP 登録の判定
- `wsl.ps1`: WSL2 とディストロの導入、WSL 本体の版の確認と更新。`Get-WslUpdateStatus -Repo microsoft/WSL`
  が導入済みの版と GitHub の最新リリースを比べて状態（`not-installed` / `unknown` / `up-to-date` /
  `skipped-from-wsl` / `available`）と起動中のディストロを返す。`available` なら、利用側が案内と y/N を出して
  `Update-WslPackage -Latest <版>` を呼ぶ（`updated` / `not-yet-available` / `failed` / `skipped-from-wsl`
  を返す）。更新は WSL の VM を止めるので、WSL から起動されているときは実行しない。GitHub で公開されて
  から `wsl --update` で取れるまでずれることがあり、版が上がらなければ `not-yet-available` になる。
  `.wslconfig` も扱う。無いと WSL が使えるメモリは物理メモリの半分になる。`Get-WslConfigRecommendation -TotalGB <GB> -Policy @{ ReserveMinGB; ReserveRatio; SwapMaxGB }`
  が memory（物理メモリ − max(ReserveMinGB, 物理メモリ × ReserveRatio)）と swap（min(SwapMaxGB, memory / 2)）の
  推奨値を計算し、`Get-WslConfigLines` がファイルの行を組み立てる。`Get-WslConfigStatus -Policy <同じ割合>` は
  doctor 向けの状態（`missing` / `not-needed` / `no-section` / `ok`）と `[wsl2]` 節の memory / swap を返す。
  値は PC ごとに違うので同期の対象にせず、作るかどうかの y/N と割合は利用側が持つ。既存のファイルは書き換えない
- `store.ps1`: Microsoft Store の自動更新ポリシーの確認（`Test-StoreAutoUpdateDisabled`）と停止
  （`Disable-StoreAutoUpdate`、要管理者）。Store の自動更新は作業中の WSL を止めることがあるが、止めると
  WSL 以外の Store アプリも更新されなくなるので、booch-win からは呼ばない。止めるかどうかは利用側の
  config で決める
- `browser.ps1`: Chrome / Edge の更新（`Update-Browser -Name Chrome|Edge`）。設定画面の「更新を確認」と同じ
  COM の on-demand API（`Update3WebMachine`）で確認し、新しい版があれば導入する。管理者権限は要らない。
  CLI からの呼び出し（`updater.exe --wake` / `MicrosoftEdgeUpdate.exe /ua`）は前回の確認から一定時間が過ぎるまで
  確認しないので使わない。winget も使わない（Chrome の安定版を Beta の ID と取り違えることがあり、Edge は
  winget から更新できない）。ブラウザが起動中なら新しい版は次の起動で切り替わるので、そのときは再起動を
  促す（再起動は代わりにしない）。doctor 向けに `Show-BrowserStatus -Name <n>`（版と再起動待ちの 1 行）を
  使える。全ユーザー向けの導入だけが対象
- `apidoc.ps1`: `lib/*.ps1` のヘッダと公開関数を抽出して `booch-win help` を組み立てる
- `bootstrap.ps1`: 消費側から booch-win を取り込むためのルート解決とロード対象一覧
- `scaffold.ps1`: booch-win を使う repo の雛形を `templates/` から生成する

個人や環境に固有の「何を入れるか」は dotfiles 側の `setup-win/dotfiles-win.config.ps1` に置き、ここには置きません。

### 消費側からの取り込み（`bootstrap.ps1`）

dotfiles-win のようなエントリスクリプトは、`lib/bootstrap.ps1` を dot-source して booch-win を
取り込みます。`bootstrap.ps1` を読む前に、ルートが決まっている必要があります。そのためエントリは、
`Resolve-BoochWinRoot` と同じ候補順（`BOOCH_WIN_ROOT` → `vendor/booch-win` → `../booch-win`）で
`lib/bootstrap.ps1` のある場所を自前で探します。見つけたルートから bootstrap と lib を読みます
（`booch-win scaffold` が生成する `dotfiles-win.ps1` がこの形です）。

```powershell
# $root: 上の候補順で lib/bootstrap.ps1 が見つかった booch-win のルート
. (Join-Path $root 'lib\bootstrap.ps1')
foreach ($f in Get-BoochWinLibFile -Root $root) { . $f }   # ★エントリのトップレベルで dot-source
```

- `Resolve-BoochWinRoot`: `BOOCH_WIN_ROOT` → `vendor/booch-win` → 隣の `../booch-win` →
  旧構成（`-SetupWinDir` に lib を同梱）の順にルートを解決する。Linux 側 booch の `BOOCH_ROOT`
  解決と対称で、エントリが自前で探すときの候補順もこれに合わせる。
- `Get-BoochWinLibFile`: dot-source すべき `lib/*.ps1`（`bootstrap.ps1` と `apidoc.ps1` を除き、
  `common.ps1` を先頭にした一覧）を返す。新しい lib を足せば、消費側を変えずにロード対象へ入る。
- **ロードは必ずエントリのトップレベルで回す**（1 関数に隠蔽しない）。lib はエントリが定義する
  `$Script:` 変数を参照する設計で、関数内 dot-source では呼び出し元スコープへ伝播しないため。
  詳細は `booch-win help bootstrap`。

## API を引く（`booch-win help`）

各 `lib/*.ps1` の公開 API は、ソースを開かずに補助 CLI `bin/booch-win.ps1` で確認できます
（Linux 側 booch の `booch help` に対応）。出力はソース（冒頭ヘッダ＋トップレベル関数）から
生成するので、別途 API doc をメンテしません。

```powershell
./bin/booch-win.ps1 help            # モジュール一覧（name + 1 行説明）
./bin/booch-win.ps1 help winget     # winget.ps1 のヘッダ全文 + 公開関数シグネチャ
./bin/booch-win.ps1 help sync
./bin/booch-win.ps1 version         # バージョン（VERSION ファイル）
```

help がそのまま API doc になるよう、`lib/*.ps1` を足したり変えたりするときは次を守ります。

- **ファイル冒頭ヘッダの最初の非空行を、自己完結した 1 行説明にする**（`lib/<name>.ps1: 概要` の
  形式。索引に出る）。
- **公開したい処理はトップレベル関数**にする（PowerShell は dot-source で全関数が見えるため、
  prefix ではなくトップレベルかどうかで公開面を判断する。関数内のネスト定義は help に出ない）。
- 型制約付き引数は `[type]$name` として自動併記される。

新しい `lib/*.ps1` を足せば `booch-win help` に自動で載ります（登録簿の更新は不要）。抽出規約の
詳細は `lib/apidoc.ps1` の冒頭コメントを基準にします。

## 開発・テスト

- Tier1（自動、CI）: `tests/*.Tests.ps1`（Pester 6 以上。winget / gh / git などをモックしてロジックを検証）と
  PSScriptAnalyzer、構文 parse を GitHub Actions（`windows-latest`）で実行する。同じ CI で、
  `scripts/tagpr/` が `tagpr.yml` の呼ぶ commit と一致するかも確かめる。ローカルでは次のとおり:

  ```powershell
  Import-Module Pester -MinimumVersion 6.0.0   # 無ければ Install-Module Pester -MinimumVersion 6.0.0 -Scope CurrentUser
  Invoke-Pester -Path ./tests
  $paths = @('./win.ps1') + @(Get-ChildItem ./lib, ./bin -Filter '*.ps1' | ForEach-Object FullName); foreach ($path in $paths) { Invoke-ScriptAnalyzer -Path $path -Settings ./PSScriptAnalyzerSettings.psd1 }
  node scripts/tagpr/verify-subtree.mjs   # scripts/tagpr/ と tagpr.yml の SHA の一致（HEAD を見るので commit 後に回す）
  ```

- Tier2（手動、実環境）: 実 winget、実認証、実 clone までのスモークは、使い捨ての
  Windows Sandbox で行う。手順は [`tests/sandbox/manual-smoke.md`](tests/sandbox/manual-smoke.md)。
  ホスト型 CI には winget が無く、対話認証と UAC も通せないので、ここは自動化できない。

## 雛形を生成する（`booch-win scaffold`）

booch-win を使う新しい dotfiles-win リポジトリの骨組みを生成できる（Linux 側 booch の
`booch init` に対応）。生成物は `templates/dotfiles-win/` の複製で、**既存ファイルは上書き
しない**（冪等。`-Force` で上書き）。git は触らないので、submodule 追加などは生成された
README の手順に従う。

```powershell
./bin/booch-win.ps1 scaffold dotfiles-win -Path C:\path\to\new-dotfiles
```

生成されるのは `setup-win/{dotfiles-win.ps1, dotfiles-win.config.ps1, dotfiles-win,
dotfiles-win.cmd}`、`README.md`、`CLAUDE.md`、`.gitattributes` の最小構成。生成直後に booch-win を
`vendor/booch-win` へ submodule 追加すれば `setup-win/dotfiles-win.ps1 help` / `doctor` が
動く（開発中は `BOOCH_WIN_ROOT` で booch-win の場所を明示してもよい）。生成される
`dotfiles-win.ps1` は「booch-win を解決して lib をロードし、config を読んで dispatch する」
最小スケルトンで、`setup` / `sync` は用途に合わせて肉付けする前提（TODO コメントあり）。

## リリース

バージョンはルートの [`VERSION`](VERSION)（SemVer 1 行）に持つ。`booch-win version` と git タグ
`v<...>` をこれに一致させる。各版はタグと GitHub Release（ノートは CHANGELOG の節）で示し、配布は
clone / submodule（tarball は付けない）。**消費側（dotfiles-win）は submodule をリリースタグに
pin する**（`vendor/booch-win` を新タグへ進めてコミット）。

リリースは [tagpr](https://github.com/Songmu/tagpr) で行う。処理は
[kan/tagpr-scripts](https://github.com/kan/tagpr-scripts) の共通の workflow とスクリプトで、
`scripts/tagpr/` に `git subtree` で取り込んでいる（設定はルートの `.tagpr`）。各段の挙動と、run が
失敗したときの扱いは tagpr-scripts の README「The tagpr workflow」を基準にする。変更は PR で入れ、利用者に
届く変更はその PR で `CHANGELOG.md` の `## [Unreleased]` に書く（CLAUDE.md「変更の入れ方（PR 運用）」）。

1. main へのマージのたびに `.github/workflows/tagpr.yml` がリリース PR を作り直す。`VERSION` と
   CHANGELOG の版の節はリリース PR が書く。
2. 版は既定で patch。`enhancement` の PR がマージされていれば minor。リリース PR に
   `tagpr:minor` / `tagpr:major` を付けても上げられる（`tagpr-label.yml` がラベルの変化で
   リリース PR を作り直す）。
3. **リリース PR のマージがリリースの実行にあたる。バージョン bump と同じく、指示があってから
   マージする**。tagpr の run が赤のリリース PR はマージしない。リリース PR は GITHUB_TOKEN で
   作られるので `ci.yml` などの PR の CI は走らない（検査結果が付かないのは正常）。リリース PR が
   変えるのは `VERSION` と `CHANGELOG.md` だけで、検査は tagpr の run と `release.yml` が担う。
4. マージ後の run がタグを打ち、そのタグで `.github/workflows/release.yml` を起動する。
   `release.yml` はタグを検査し（下記）、CHANGELOG の節を本文にして GitHub Release を作る。
5. 消費側の pin を更新する（dotfiles の `vendor/booch-win` を新タグへ）。

プレリリース（`vX.Y.Z-rc.1`）は main に手で annotated のタグを打って push する。`release.yml` の
`push: tags` が動き、本文は `## [Unreleased]` になる。`VERSION` は前の版のままにする（rc に
書き換えると tagpr が版を書き換えられない）。`release.yml` はプレリリースのタグでは `VERSION` との
一致を検査しない。

**タグは annotated で打つ**。lightweight タグは `git describe`（`--tags` 無し）から無視される。
そのため、消費側が `git submodule status` / `git describe` で pin 先を確認すると
1 つ前のリリースが表示される。tagpr のタグは共通の workflow が annotated にする（tagpr-scripts の
README「The tagpr workflow」）。手で打つタグは `git tag -a` で打つ。過去のタグは
lightweight（`v0.1.0`〜`v0.5.1` / `v0.7.0`〜`v0.13.0`）と annotated が混在している。配布済みのタグを
貼り直しても、手元に古いタグを持つ clone は fetch で更新されず種別が食い違うので、打ち直さずに
今後のタグだけを揃える（過去版を pin して確認する側は `git describe --tags` を使えば混在の影響を
受けない）。annotated であることと、`VERSION` がタグ名と一致することは、`release.yml` が Release を
作る前に検査する。打ち間違えればこのワークフローが失敗し、Release も作られない。

CHANGELOG の末尾のリンクは、v0.30.0 までが `compare/vA...vB`、以降が `releases/tag/vX.Y.Z`。
過去の `compare/` のリンクは書き換えない（形が混ざっても読み取りに支障は無い）。

## 将来

dotfiles-win のオーケストレーションのうち、sync（`Invoke-BoochWinSync`）、cleanup
（`Invoke-BoochWinCleanup`）、autoremove（`Invoke-BoochWinAutoremove`）の組み立ては、すでに
booch-win 側にある。doctor と setup 全体（UAC 昇格、自己更新、再起動を含む）は利用側に固有の処理が多いので、
当面は利用側のエントリに残す。doctor の汎用フレーム（`Show-ToolList` など）は `lib/doctor.ps1` にある。

## ライセンス

MIT

