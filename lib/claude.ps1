#Requires -Version 5.1
#
# lib/claude.ps1: 機構 — Claude Code 本体・marketplace・プラグインの導入と更新
#
# dotfiles-win.ps1 から dot-source される。どのプラグインを有効化するか
# ($ClaudePlugins) は個人選択なので dotfiles-win.config.ps1。

# PATH 上の claude 実体 (アプリケーション) を返す (未導入なら $null)。
#
# **CLI 呼び出しは必ずこれ経由にする。ベア名の `& claude ...` を書かないこと。** 呼び出し側の
# スコープに claude という関数やエイリアスがあると、PowerShell のコマンド解決はそちらを優先
# するので、本ライブラリの CLI 呼び出しが丸ごとそこへ乗っ取られる (対話プロファイルで claude を
# ラップしている環境で実際に起きる)。Linux 版 booch が固定バイナリ ($BOOCH_CLAUDE_BIN) を
# 直叩きしているのと同じ理由。-CommandType Application は関数・エイリアス・.ps1 シムを除く。
#
# 解決結果はキャッシュしない — Install-ClaudeCode の前後で有無が変わるため。
function Get-ClaudeCommand {
    return (Get-Command 'claude' -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1)
}

# claude 本体が導入済みか。Test-Cmd 'claude' の代わりに使う — Test-Cmd は種別を絞らない
# Get-Command なので、同名の関数・エイリアスがあると未導入でも $true になり、導入処理が
# 「導入済み」へ分岐して黙って何もしない。
function Test-ClaudeInstalled {
    return [bool](Get-ClaudeCommand)
}

# CLAUDE_CONFIG_DIR の値 (空 = 未設定) に対応する実際の config dir を返す。
# Claude Code は認証・settings.json・プラグイン・履歴・user スコープ MCP をこの dir 単位で
# 分けるので、複数アカウントを使い分ける利用側はここを切り替えて回す。
function Get-ClaudeConfigPath {
    param([string]$ConfigDir = '')
    if ($ConfigDir) { return $ConfigDir }
    return (Join-Path $HOME '.claude')
}

# CLAUDE_CONFIG_DIR を被せる。空文字は「未設定に戻す」= 既定の dir。
#
# **既定の dir を明示的に設定してはいけない** (だから既定は空文字で表す)。Claude Code の
# グローバル設定 .claude.json の置き場は「CLAUDE_CONFIG_DIR があればその配下、無ければ
# $HOME\.claude.json」という決まりなので、$HOME\.claude を明示すると
# $HOME\.claude\.claude.json という別ファイルへ切り替わり、user スコープ MCP・プロジェクト
# 履歴・信頼状態が失われたように見える。空文字を代入するのも不可 (空のパスとして扱われる)。
function Set-ClaudeConfigDir {
    param([string]$ConfigDir = '')
    if ($ConfigDir) {
        $env:CLAUDE_CONFIG_DIR = $ConfigDir
    } else {
        Remove-Item Env:CLAUDE_CONFIG_DIR -ErrorAction SilentlyContinue
    }
}

# 渡された scriptblock を指定 config dir の下で実行し、終了後に呼び出し元の
# CLAUDE_CONFIG_DIR へ戻す (Invoke-WithGitHubHttps と同じ作法)。複数アカウントを順に
# 回す処理が、呼び出し元の環境を書き換えたまま返らないようにするためのもの。
function Invoke-WithClaudeConfigDir {
    param(
        [string]$ConfigDir = '',
        [Parameter(Mandatory)][scriptblock]$Script
    )
    $saved = $env:CLAUDE_CONFIG_DIR
    try {
        Set-ClaudeConfigDir $ConfigDir
        & $Script
    } finally {
        Set-ClaudeConfigDir $saved
    }
}

# Claude Code 本体の版を返す (未導入 / 取得失敗は空文字)。
# `claude --version` は "2.1.220 (Claude Code)" のように版の後ろに製品名が付くので、
# 先頭行から版だけを取り出す (プラグインの版表示と粒度を揃えるため)。
function Get-ClaudeVersion {
    $cmd = Get-ClaudeCommand
    if (-not $cmd) { return '' }
    $out = Invoke-Quiet { & $cmd --version 2>&1 | Out-String }
    if (-not $out) { return '' }
    $line = ($out -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 1)
    if (-not $line) { return '' }
    if ($line -match '\d+\.\d+\.\d+[^\s]*') { return $Matches[0] }
    return $line.Trim()
}

# 実行中の Claude Code プロセスを列挙する (未起動なら空配列)。
# npm でのグローバル更新は実行中の claude.exe を置き換えられないため、その判定に使う。
function Get-ClaudeProcess {
    return @(Get-Process -Name 'claude' -ErrorAction SilentlyContinue)
}

# Claude Code 本体を導入/更新する。導入済みなら claude update、失敗時や
# 未導入時は npm でグローバル導入する (node/npm は winget で導入済み前提)。
# 版は導入の前後で取り直して報告する。後の版だけを見ると更新しても
# 「already installed」としか出ず、本体だけプラグイン (Enable-ClaudePlugin) と
# 非対称に「何が上がったか」が読めなくなる。
function Install-ClaudeCode {
    $cmd = Get-ClaudeCommand
    if ($cmd) {
        $old = Get-ClaudeVersion
        Write-Info 'Updating Claude Code...'
        Invoke-Quiet { & $cmd update 2>&1 | Out-Null }
        if ($LASTEXITCODE -ne 0 -and (Test-Cmd 'npm')) {
            # npm はグローバル更新の前に既存パッケージを一時ディレクトリへ退避コピーするので、
            # claude.exe が起動したままだと copyfile が EBUSY で落ちる (Claude Code の
            # セッションから setup を回すと必ず踏む)。どのみち成功しないので、生の npm エラー
            # を出さずにスキップし、claude を閉じた後の再実行へ委ねる。
            $running = Get-ClaudeProcess
            if ($running.Count -gt 0) {
                Write-Warn "Claude Code: 実行中 ($($running.Count) プロセス) のため npm での更新をスキップ (claude 終了後に再実行)"
            } else {
                & npm install -g '@anthropic-ai/claude-code'
            }
        }
        $new = Get-ClaudeVersion
        if ($old -and $new -and $old -ne $new) {
            Write-Ok "Claude Code: updated ($old -> $new)"
        } elseif ($new) {
            Write-Ok "Claude Code: already installed ($new)"
        } else {
            Write-Ok 'Claude Code: already installed'
        }
    } else {
        if (Test-Cmd 'npm') {
            Write-Info 'Installing Claude Code...'
            & npm install -g '@anthropic-ai/claude-code'
            if ($LASTEXITCODE -eq 0) {
                $new = Get-ClaudeVersion
                if ($new) { Write-Ok "Claude Code: installed ($new)" } else { Write-Ok 'Claude Code: installed' }
            } else {
                Write-Fail 'Claude Code: install failed'
            }
        } else {
            Write-Fail 'npm が見つからないため Claude Code をインストールできません'
        }
    }
}

# claude plugin list の出力から、セッション限定プラグインの節を取り除いて返す。
# `--plugin-dir` / `--plugin-url` や環境変数 CLAUDE_CODE_PLUGIN_DIRS で読み込まれたプラグインは、
# 導入済みの一覧の後ろに `Session-only plugins (...)` という節で並ぶ (状態は `loaded`)。
# 端末がその環境変数を設定していると (エディタ統合など)、どの config dir の一覧にも現れる。
# config dir に導入されたものではないので、導入済みとして数えない。
# 節は字下げの無い見出し行で始まり、次の見出し行か末尾で終わる。見出しの文言が変わったら
# 何も削らない (従来の挙動に戻るだけで、導入済みの節を誤って落とすことは無い)。
function Remove-ClaudeSessionPluginSection {
    param([string]$Output)
    $kept = New-Object System.Collections.Generic.List[string]
    $skip = $false
    foreach ($line in ($Output -split "`r?`n")) {
        if ($line -match '^\S') { $skip = ($line -match '^Session-only plugins') }
        if (-not $skip) { $kept.Add($line) }
    }
    return ($kept -join "`n")
}

# claude plugin list の出力から、Claude Code 本体に同梱の組込みプラグイン (`<name>@builtin`) の
# 項目を取り除いて返す。config dir に導入されたものではなく、版も表示されず、uninstall もできない
# (`not_installed` で失敗する) ので、導入済みとして数えない。
# 節の見出しの文言ではなく id の接尾辞で判定する (`--json` は scope を user で返すので、
# Get-ClaudePluginName と同じ判定にそろえる)。項目は ❯ 行から次の ❯ 行か見出し行の手前まで。
# 節の見出し行 (`Built-in plugins:`) は残る (読む側は ❯ / Version / Status 行しか見ない)。
function Remove-ClaudeBuiltinPlugin {
    param([string]$Output)
    $kept = New-Object System.Collections.Generic.List[string]
    $skip = $false
    foreach ($line in ($Output -split "`r?`n")) {
        if ($line -match '^\s*❯\s+(\S+)') { $skip = ($Matches[1] -like '*@builtin') }
        elseif ($line -match '^\S') { $skip = $false }
        if (-not $skip) { $kept.Add($line) }
    }
    return ($kept -join "`n")
}

# claude plugin list の出力 (導入済みの分) を 1 つの文字列で返す。判定の使い回し用 (複数
# プラグインを同一スナップショットで判定でき、list 呼び出しを 1 回に抑える)。
# セッション限定プラグインの節 (Remove-ClaudeSessionPluginSection) と、組込みプラグイン
# (Remove-ClaudeBuiltinPlugin) は含めない。
function Get-ClaudePluginList {
    $cmd = Get-ClaudeCommand
    if (-not $cmd) { return '' }
    $out = Invoke-Quiet { & $cmd plugin list 2>&1 | Out-String }
    if (-not $out) { return '' }
    return (Remove-ClaudeBuiltinPlugin (Remove-ClaudeSessionPluginSection $out))
}

# `claude plugin list` の導入済みプラグイン名 (plugin@marketplace の plugin 部分) を配列で返す
# (claude 不在なら空)。`--json` の scope で判定し、セッション限定 (`session`) のものは除く。
# 組込みプラグインは scope が user で返るので、id の接尾辞 (`@builtin`) で除く。
# 削除候補の算出に使うので、表示用の出力の書式ではなく構造化された出力を優先する
# (Get-ClaudeMarketplaceName と同じ方針)。`--json` を持たない古い CLI だけ表示用の出力から拾う。
function Get-ClaudePluginName {
    $cmd = Get-ClaudeCommand
    if (-not $cmd) { return @() }
    $json = Invoke-Quiet { & $cmd plugin list --json 2>$null | Out-String }
    if ($LASTEXITCODE -eq 0 -and $json) {
        # JSON の前に通知などが混ざって変換できなければ、古い CLI と同じく表示用の出力へ落とす
        # (Get-ClaudeMarketplaceName と同じ)。空の一覧は返さない (autoremove の判断を誤らせる)。
        try {
            return @(($json | ConvertFrom-Json -ErrorAction Stop) |
                Where-Object { $_.scope -ne 'session' -and $_.id -notlike '*@builtin' } |
                ForEach-Object { ($_.id -split '@')[0] })
        } catch {
            Write-Verbose "plugin list --json を解釈できない: $_"
        }
    }
    $names = New-Object System.Collections.Generic.List[string]
    foreach ($line in ((Get-ClaudePluginList) -split "`r?`n")) {
        if ($line -match '^\s*❯\s+(\S+)') {
            $names.Add(($Matches[1] -split '@')[0])
        }
    }
    return $names.ToArray()
}

# doctor 向け: 導入済み claude プラグインを claude 行の直下にネストして版付きで列挙する
# (情報表示)。最新比較は単一の取得先が無いため行わない (Linux setup/doctor.sh と同じ思想)。
# claude plugin list を 1 回だけパースし、enabled は緑、それ以外は状態を添えて黄で出す。
# claude 未導入のときは何も出さない (claude ツール行が既に MISSING を示すため)。取得失敗
# のときだけ SKIP 行をネスト表示する。$missing には影響しない (情報表示のため)。
# Indent はラベルの前置き。既定は claude 行の 1 段下 (2 スペース)。config dir ごとの行を
# 間に挟む消費側は、さらに 1 段下げるために '    ' を渡す (でないとプラグインが dir 行と
# 同じ深さに並び、どの dir のものか読めなくなる)。
function Show-ClaudePlugins {
    param([string]$Indent = '  ')
    if (-not (Test-ClaudeInstalled)) {
        return
    }
    $out = Get-ClaudePluginList
    if (-not $out) {
        Write-Status "$Indent(plugins)" 'SKIP' Yellow 'プラグイン情報を取得できません'
        return
    }
    # 出力は「  ❯ name@marketplace / Version: x / Scope: y / Status: ✔ enabled」の
    # ブロックの繰り返し。name と version を拾い、Status 行で 1 プラグイン分を出す。
    $name = ''; $ver = ''
    foreach ($line in ($out -split "`r?`n")) {
        if ($line -match '^\s*❯\s+(\S+)') {
            $name = ($Matches[1] -split '@')[0]; $ver = ''
        } elseif ($line -match '^\s*Version:\s*(\S+)') {
            $ver = $Matches[1]
        } elseif ($line -match '^\s*Status:\s*(.+?)\s*$') {
            # 「✔ enabled」等。チェックマークの有無に依らず末尾語を状態として使う。
            $st = ($Matches[1] -split '\s+')[-1]
            if ($st -eq 'enabled') {
                Write-Status "$Indent$name" 'OK' Green $ver
            } else {
                Write-Status "$Indent$name" 'WARN' Yellow "$ver ($st)"
            }
        }
    }
}

# doctor 向け: 宣言した marketplace が登録されているかを列挙する (情報表示)。
# **プラグイン行では代替できない** — marketplace 側が消えても、既に入っているプラグインは
# enabled のまま古い版で居座るので、Show-ClaudePlugins だけ見ていると凍結に気付けない
# (Linux 側で kan/pike の marketplace.json 消失を数日見逃した)。setup の警告は実行を見て
# いないと流れて消えるため、状態として見る場所が要る。
# $Marketplaces は @{ Repo='owner/name'; Name='表示名' } の配列 (config の $ClaudeMarketplaces)。
# 判定は list の "Source: GitHub (owner/name)" を固定文字列で照合する (名前だけの照合より、
# 参照先の付け替えにも気付ける)。Add-ClaudeMarketplace は Get-ClaudeMarketplaceName の名前と
# 完全一致で判定するので、ここで表示名 (Name) の一致も見る。
function Show-ClaudeMarketplaces {
    param(
        # 既定は空 = 何も出さない。Mandatory にすると宣言を空にした瞬間 (marketplace を全部
        # やめた等) にパラメータバインドの終了エラーで doctor ごと落ちる。Show-ClaudePlugins と
        # 同じく「出すものが無ければ黙る」に揃える。
        [object[]]$Marketplaces = @(),
        [string]$Indent = '  '
    )
    if (-not $Marketplaces) { return }
    if (-not (Test-ClaudeInstalled)) { return }
    $cmd = Get-ClaudeCommand
    $list = Invoke-Quiet { & $cmd plugin marketplace list 2>&1 | Out-String }
    if (-not $list) {
        Write-Status "${Indent}(marketplaces)" 'SKIP' Yellow 'marketplace 情報を取得できません'
        return
    }
    # 表示名は repo パスではなく marketplace.json の name が決めるので、**参照先 (Repo) と
    # 表示名 (Name) の両方**を見る。Repo だけ一致して Name が違う状態だと、doctor は緑なのに
    # Add-ClaudeMarketplace (Name で判定) が毎回 add をやり直し、Enable-ClaudePlugin の
    # plugin@<Name> も解決できない ―― 一番気付きにくいので専用の警告を出す。
    $names = @()
    foreach ($line in ($list -split "`r?`n")) {
        if ($line -match '^\s*❯\s+(\S+)') { $names += ($Matches[1] -split '@')[0] }
    }
    foreach ($m in $Marketplaces) {
        $byRepo = $list -match [regex]::Escape("($($m.Repo))")
        $byName = $names -contains $m.Name
        if ($byRepo -and $byName) {
            Write-Status "${Indent}mkt:$($m.Name)" 'OK' Green $m.Repo
        } elseif ($byRepo) {
            Write-Status "${Indent}mkt:$($m.Name)" 'WARN' Yellow `
                "$($m.Repo) は登録済みだが表示名が宣言と違う (登録名: $($names -join ', '))"
        } else {
            Write-Status "${Indent}mkt:$($m.Name)" 'WARN' Yellow `
                "未登録 ($($m.Repo))。marketplace が消えた / 改名された可能性"
        }
    }
}

# 導入済みプラグインの版を返す (未導入・取得失敗なら空文字)。list の
# 「❯ <plugin@marketplace>」行で対象ブロックに入り、そのブロック最初の Version: を読む。
# 別の ❯ 行に入ったら解除するので、Version 行を持たないブロックで次のプラグインの版を
# 誤って拾わない。$Plugin は plugin@marketplace の完全一致で照合する。
function Get-ClaudePluginVersion {
    param(
        [Parameter(Mandatory)][string]$Plugin,   # plugin@marketplace
        [string]$PluginList
    )
    if (-not $PluginList) { $PluginList = Get-ClaudePluginList }
    if (-not $PluginList) { return '' }
    $inBlock = $false
    foreach ($line in ($PluginList -split "`r?`n")) {
        if ($line -match '^\s*❯\s+(\S+)') {
            $inBlock = ($Matches[1] -eq $Plugin)
        } elseif ($inBlock -and $line -match '^\s*Version:\s*(\S+)') {
            return $Matches[1]
        }
    }
    return ''
}

# プラグインが導入済みかを返す。list の「❯ <plugin@marketplace>」行の id を $Plugin と
# 完全一致で比べる (Get-ClaudePluginVersion と同じ判定)。名前だけを語境界で見ると、
# `pike` が `pike-todo@acme` に一致し (`\b` は `-` の手前でも成立する)、marketplace 違いの
# 同名プラグインも導入済みになる。Version 行を持たない項目もあるので、版の有無では代用しない。
# $Plugin に `@` が無い (marketplace を省いた) ときは、id の plugin 部分と完全一致で比べる。
# `claude plugin install` は名前だけでも受けるので、そう書いた呼び出し側を毎回 install に回さない。
function Test-ClaudePluginInstalled {
    param(
        [Parameter(Mandatory)][string]$Plugin,   # plugin@marketplace (plugin だけも可)
        [string]$PluginList
    )
    if (-not $PluginList) { $PluginList = Get-ClaudePluginList }
    $bare = -not $Plugin.Contains('@')
    foreach ($line in ($PluginList -split "`r?`n")) {
        if ($line -notmatch '^\s*❯\s+(\S+)') { continue }
        $id = if ($bare) { ($Matches[1] -split '@')[0] } else { $Matches[1] }
        if ($id -eq $Plugin) { return $true }
    }
    return $false
}

# 渡された scriptblock を実行する間だけ、github SSH→HTTPS 書き換えの GIT_CONFIG_*
# を環境変数に立てる (Linux job_claude と同じ手当て)。プラグイン/マーケットプレイスの
# clone が github SSH (git@github.com:) になると、非対話では ssh.exe + 1Password で
# 鍵に届かず失敗/ハングしうるため、取得の間だけ HTTPS へ寄せる。終了後は元へ戻す。
# claude を & で呼ぶのは finally より前なので $LASTEXITCODE は保全される。
function Invoke-WithGitHubHttps {
    param([Parameter(Mandatory)][scriptblock]$Script)
    $saved = @{
        Count = $env:GIT_CONFIG_COUNT
        Key0  = $env:GIT_CONFIG_KEY_0
        Val0  = $env:GIT_CONFIG_VALUE_0
    }
    try {
        $env:GIT_CONFIG_COUNT   = '1'
        $env:GIT_CONFIG_KEY_0   = 'url.https://github.com/.insteadOf'
        $env:GIT_CONFIG_VALUE_0 = 'git@github.com:'
        & $Script
    } finally {
        $env:GIT_CONFIG_COUNT   = $saved.Count
        $env:GIT_CONFIG_KEY_0   = $saved.Key0
        $env:GIT_CONFIG_VALUE_0 = $saved.Val0
    }
}

# 外部マーケットプレイス (組込みの claude-plugins-official 以外。例: openai-codex) を
# 追加する。冪等 — 既に追加済みなら何もしない。clone は Invoke-WithGitHubHttps 経由で
# HTTPS へ寄せる。$Name は claude plugin marketplace list 上の表示名 (例: openai-codex)。
function Add-ClaudeMarketplace {
    param(
        [Parameter(Mandatory)][string]$Repo,   # owner/name
        [Parameter(Mandatory)][string]$Name    # marketplace list 上の表示名
    )
    $cmd = Get-ClaudeCommand
    if (-not $cmd) { return }
    # 登録済みの名前と完全一致で比べる。表示用の一覧を語境界で見ると、`acme` が登録済みの
    # `acme-tools` に一致して add を飛ばす (`\b` は `-` の手前でも成立する)。
    if ((Get-ClaudeMarketplaceName) -contains $Name) {
        Write-Ok "$Name marketplace: already added"
        return
    }
    Write-Info "Adding $Name marketplace..."
    Invoke-WithGitHubHttps {
        Invoke-Quiet { & $cmd plugin marketplace add $Repo 2>&1 | Out-Null }
    }
    if ($LASTEXITCODE -eq 0) {
        Write-Ok "$Name marketplace: added"
    } else {
        Write-Fail "$Name marketplace: add failed (ネットワーク / 認証を確認してください)"
    }
}

# `claude plugin marketplace list` の登録済み marketplace 名を配列で返す (claude 不在なら空)。
# `--json` は利用者が add したものだけを返す。表示用の出力は組込み (`Source: Built in`) や
# `From claude.ai:` の未登録分まで `❯` 行で並べるので、それを数えると autoremove が毎回
# リスト外として候補に出す。`--json` を持たない古い CLI だけ表示用の出力から拾う。
function Get-ClaudeMarketplaceName {
    $cmd = Get-ClaudeCommand
    if (-not $cmd) { return @() }
    $json = Invoke-Quiet { & $cmd plugin marketplace list --json 2>$null | Out-String }
    if ($LASTEXITCODE -eq 0 -and $json) {
        # JSON の前に通知などが混ざって変換できなければ、表示用の出力へ落とす。
        # Add-ClaudeMarketplace が setup の途中で呼ぶので、例外で setup ごと止めない。
        try {
            return @(($json | ConvertFrom-Json -ErrorAction Stop) | ForEach-Object { $_.name })
        } catch {
            Write-Verbose "marketplace list --json を解釈できない: $_"
        }
    }
    $out = Invoke-Quiet { & $cmd plugin marketplace list 2>&1 | Out-String }
    $names = New-Object System.Collections.Generic.List[string]
    foreach ($line in ($out -split "`r?`n")) {
        if ($line -match '^\s*❯\s+(\S+)') {
            $names.Add(($Matches[1] -split '@')[0])
        }
    }
    return $names.ToArray()
}

# claude の出力から、警告行に載せる 1 行の理由を作る。CLI の出力書式に依存する処理なので
# ここに置く (Linux booch の _booch_claude_reason と対)。
#   - 空白と改行を潰して 1 行にする
#   - claude は進捗と結果を同じ行に吐くので、失敗マーカー (✘) 以降を本文とみなして前を落とす。
#     マーカーが無ければ何も削らない (書式が変わっても壊れず、切り詰めだけが効く)
#   - 長すぎると読めないので Max 文字で切る
function Get-ClaudeFailureReason {
    param(
        [string]$Output,
        [int]$Max = 140
    )
    $msg = ($Output -replace '\s+', ' ').Trim()
    # 序数比較で探す。String.IndexOf(String) の既定は culture-sensitive (PS5.1 は
    # CurrentCulture、PS7 は ICU) で、意図はただの部分文字列探索なので Ordinal を明示する。
    $marker = $msg.IndexOf('✘ ', [StringComparison]::Ordinal)
    if ($marker -ge 0) { $msg = $msg.Substring($marker + 2).Trim() }
    if ($msg.Length -gt $Max) { $msg = $msg.Substring(0, $Max) + '…' }
    return $msg
}

# marketplace 更新の失敗時に括弧へ入れる注記。理由が取れればそれを、取れなければ従来の案内を
# 返す。**空の括弧にしない** —— claude が無言で落ちた (kill された / 出力を吐かない) ときに
# 「update failed ()」になると、理由を出す前より情報が減る。
function Get-ClaudeUpdateFailureNote { # Output
    param([string]$Output)
    $reason = Get-ClaudeFailureReason $Output
    if ($reason) { return $reason }
    return '既存の clone のまま続行します。ネットワーク / 認証を確認してください'
}

# marketplace を最新化する (プラグイン有効化より前に呼ぶ)。-Name を渡せばその 1 つだけ。
#
# Add-ClaudeMarketplace は「未登録なら add」しかしないので、これが無いと marketplace の
# clone が追加時の版のまま古びる。marketplace 側で更新されたプラグイン (スキル・コマンド)
# が、何度 setup を回しても永久に降ってこない状態になる。
#
# **出力を Out-Null で捨てない。** claude は「1 marketplace could not be refreshed: <name>」
# のように**どれが壊れたか**を出力に書くので、捨てると「update failed」としか言えなくなる。
# marketplace 側が消えても既存 clone のプラグインは有効なまま古い版で居座るため、名前が
# 分からないと凍結に気付けない (Linux 側で kan/pike の marketplace.json 消失を踏んだ)。
# 全体更新が失敗したときは登録済みの名前ごとに再実行して、壊れているものだけを名指しする。
#
# 失敗は致命でない (ネットワーク断でも既存の clone のまま続行できる) ので警告に留める。
# clone の fetch を伴うため Invoke-WithGitHubHttps の下で実行する。
function Update-ClaudeMarketplace {
    param([string]$Name)
    $cmd = Get-ClaudeCommand
    if (-not $cmd) { return }

    if ($Name) {
        $out = Invoke-WithGitHubHttps {
            Invoke-Quiet { & $cmd plugin marketplace update $Name 2>&1 | Out-String }
        }
        if ($LASTEXITCODE -eq 0) {
            Write-Ok "$Name marketplace: updated"
            return
        }
        Write-Warn ("{0} marketplace: update failed ({1})" -f $Name, (Get-ClaudeUpdateFailureNote $out))
        return
    }

    Write-Info 'Updating Claude marketplaces...'
    $out = Invoke-WithGitHubHttps {
        Invoke-Quiet { & $cmd plugin marketplace update 2>&1 | Out-String }
    }
    if ($LASTEXITCODE -eq 0) {
        Write-Ok 'Claude marketplaces: updated'
        return
    }
    # 全体の非 0 は「どれかが壊れている」しか言わないので、名前ごとに引き直して内訳を出す。
    # 正常時は全体更新 1 回で済むため、この余分な実行は壊れているときだけ払う。
    Write-Warn ("Claude marketplaces: update failed ({0})" -f (Get-ClaudeUpdateFailureNote $out))
    foreach ($n in (Get-ClaudeMarketplaceName)) {
        Update-ClaudeMarketplace -Name $n
    }
}

# Claude Code のプラグインを有効化・更新する (claude-plugins-official は組込み
# マーケットプレイスなので add 不要)。
#   - 既にインストール済みかを先に判定し、未導入のときだけ install する。
#     こうすることで install の非ゼロ終了を「既に有効」で握りつぶさず、
#     本当の失敗 (ネットワーク不通 / 未認証 等) を Write-Fail で表面化できる。
#   - 導入済みなら update をかける。install だけだと初回の版で凍結し、marketplace 側で
#     更新されたプラグインが永久に降ってこない (Linux booch の booch_claude_plugin_ensure
#     と対)。update 失敗は致命でないので握り、版が変わったときだけそう報告する。
#   - $PluginList を渡すとその文字列で判定する (未指定なら都度取得)。
# $ShortName は報告に使う表示名 (例: rust-analyzer-lsp)。導入済みの判定には使わない。
function Enable-ClaudePlugin {
    param(
        [Parameter(Mandatory)][string]$Plugin,
        [Parameter(Mandatory)][string]$ShortName,
        [string]$PluginList
    )
    $cmd = Get-ClaudeCommand
    if (-not $cmd) { return }
    if (-not $PluginList) { $PluginList = Get-ClaudePluginList }
    # 導入済みかは plugin@marketplace の完全一致で見る (Test-ClaudePluginInstalled)。
    # ShortName で見ると、名前が前方一致する別のプラグインや marketplace 違いの同名
    # プラグインを導入済みと誤認し、install を飛ばす。
    if (Test-ClaudePluginInstalled -Plugin $Plugin -PluginList $PluginList) {
        # 版は update の前後で取り直す ($PluginList は update 前のスナップショットなので、
        # 後の版をそこから読むと必ず「変わっていない」になる)。
        $old = Get-ClaudePluginVersion -Plugin $Plugin -PluginList $PluginList
        Invoke-WithGitHubHttps {
            Invoke-Quiet { & $cmd plugin update $Plugin 2>&1 | Out-Null }
        }
        $new = Get-ClaudePluginVersion -Plugin $Plugin
        if ($old -and $new -and $old -ne $new) {
            Write-Ok "$ShortName plugin: updated ($old -> $new)"
        } elseif ($new) {
            Write-Ok "$ShortName plugin: already enabled ($new)"
        } else {
            Write-Ok "$ShortName plugin: already enabled"
        }
    } else {
        Write-Info "Enabling $ShortName plugin..."
        # 外部 marketplace のプラグインは clone を伴うため、github SSH→HTTPS 書き換えの
        # 下で install する (組込みプラグインでも無害)。
        Invoke-WithGitHubHttps {
            Invoke-Quiet { & $cmd plugin install $Plugin 2>&1 | Out-Null }
        }
        if ($LASTEXITCODE -eq 0) {
            Write-Ok "$ShortName plugin: installed"
        } else {
            Write-Fail "$ShortName plugin: install failed (ネットワーク / 認証を確認してください)"
        }
    }
}
