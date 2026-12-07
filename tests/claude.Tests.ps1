#requires -Version 5.1
# lib/claude.ps1 を検証する (Pester 5)。claude CLI を叩く関数は副作用の塊なので、
# 出力パース (Get-ClaudePluginVersion / Get-ClaudeVersion) と、本体導入の報告分岐
# (Install-ClaudeCode) をスタブで検証する。
# 版の取り違えは「更新されていないのに updated と報告する」等の誤報につながるため、
# ブロック境界の扱いを重点的に見る。

BeforeAll {
    $script:Root = Split-Path $PSScriptRoot -Parent
    $lib = Join-Path $script:Root 'lib'
    . (Join-Path $lib 'common.ps1')
    . (Join-Path $lib 'claude.ps1')

    # claude plugin list の実出力を模した 2 プラグイン分のブロック。
    $script:List = @'
Installed plugins:

  ❯ pike-todo@pike
    Version: 0.2.0
    Scope: user
    Status: ✔ enabled

  ❯ codex@openai-codex
    Version: 1.4.2
    Scope: user
    Status: ✔ enabled
'@

    # 実行時に存在しない可能性のある外部コマンドもモックできるよう関数スタブを置く。
    function claude { }
    function npm { }
}

Describe 'Get-ClaudePluginVersion' {
    It '対象プラグインのブロックから版を読む' {
        Get-ClaudePluginVersion -Plugin 'pike-todo@pike' -PluginList $script:List | Should -Be '0.2.0'
        Get-ClaudePluginVersion -Plugin 'codex@openai-codex' -PluginList $script:List | Should -Be '1.4.2'
    }

    It '未導入のプラグインは空文字を返す' {
        Get-ClaudePluginVersion -Plugin 'nosuch@nowhere' -PluginList $script:List | Should -BeNullOrEmpty
    }

    It 'marketplace 違いの同名プラグインを取り違えない' {
        # 完全一致で照合する (pike-todo@other は別物)。
        Get-ClaudePluginVersion -Plugin 'pike-todo@other' -PluginList $script:List | Should -BeNullOrEmpty
    }

    It 'Version 行を持たないブロックで次のプラグインの版を拾わない' {
        $list = @'
  ❯ broken@mkt
    Status: ✔ enabled

  ❯ codex@openai-codex
    Version: 1.4.2
    Status: ✔ enabled
'@
        Get-ClaudePluginVersion -Plugin 'broken@mkt' -PluginList $list | Should -BeNullOrEmpty
    }

    It 'list を渡さないときは取得しに行き、取れなければ空文字' {
        # 未指定は Get-ClaudePluginList へ委譲する。取得失敗 (claude 未導入・エラー) でも
        # 例外にせず空文字を返す。
        Mock Get-ClaudePluginList { '' }
        Get-ClaudePluginVersion -Plugin 'pike-todo@pike' | Should -BeNullOrEmpty
        Should -Invoke Get-ClaudePluginList -Times 1 -Exactly
    }
}

Describe 'Test-ClaudePluginInstalled' {
    It 'plugin@marketplace が一致すれば導入済み' {
        Test-ClaudePluginInstalled -Plugin 'pike-todo@pike' -PluginList $script:List | Should -BeTrue
    }

    It '名前がハイフンの手前まで一致する別のプラグインを導入済みとしない' {
        # 一覧にあるのは pike-todo@pike だけ。pike@pike は未導入。
        Test-ClaudePluginInstalled -Plugin 'pike@pike' -PluginList $script:List | Should -BeFalse
    }

    It 'marketplace 違いの同名プラグインを導入済みとしない' {
        Test-ClaudePluginInstalled -Plugin 'pike-todo@other' -PluginList $script:List | Should -BeFalse
    }

    It 'marketplace を省いた名前は plugin 部分と完全一致で比べる' {
        Test-ClaudePluginInstalled -Plugin 'pike-todo' -PluginList $script:List | Should -BeTrue
        Test-ClaudePluginInstalled -Plugin 'pike' -PluginList $script:List | Should -BeFalse
    }

    It 'Version 行を持たない項目も導入済みとする' {
        $list = "  ❯ broken@mkt`n    Status: ✔ enabled`n"
        Test-ClaudePluginInstalled -Plugin 'broken@mkt' -PluginList $list | Should -BeTrue
    }

    It 'list を渡さないときは取得しに行き、取れなければ未導入' {
        Mock Get-ClaudePluginList { '' }
        Test-ClaudePluginInstalled -Plugin 'pike-todo@pike' | Should -BeFalse
        Should -Invoke Get-ClaudePluginList -Times 1 -Exactly
    }
}

Describe 'Enable-ClaudePlugin' {
    BeforeEach {
        $script:Msgs = @()
        $script:Calls = @()
        Mock Write-Ok { $script:Msgs += $Msg }
        Mock Write-Info { }
        Mock Write-Fail { $script:Msgs += "FAIL: $Msg" }
        Mock Get-ClaudeCommand { 'claude' }
        Mock Invoke-WithGitHubHttps { & $Script }
        Mock Invoke-Quiet { $script:Calls += $Block.ToString(); $global:LASTEXITCODE = 0 }
        Mock Get-ClaudePluginList { $script:List }
    }

    It '名前が前方一致する別のプラグインしか無ければ install する' {
        # pike-todo@pike だけが導入済みのとき、pike は未導入として扱う (#24)。
        Enable-ClaudePlugin -Plugin 'pike@pike' -ShortName 'pike' -PluginList $script:List
        ($script:Calls -join "`n") | Should -Match 'plugin install'
        ($script:Calls -join "`n") | Should -Not -Match 'plugin update'
        $script:Msgs | Should -Be @('pike plugin: installed')
    }

    It 'marketplace 違いの同名プラグインしか無ければ install する' {
        Enable-ClaudePlugin -Plugin 'pike-todo@other' -ShortName 'pike-todo' -PluginList $script:List
        ($script:Calls -join "`n") | Should -Match 'plugin install'
        $script:Msgs | Should -Be @('pike-todo plugin: installed')
    }

    It '導入済みなら install せず update する' {
        Enable-ClaudePlugin -Plugin 'pike-todo@pike' -ShortName 'pike-todo' -PluginList $script:List
        ($script:Calls -join "`n") | Should -Match 'plugin update'
        ($script:Calls -join "`n") | Should -Not -Match 'plugin install'
        $script:Msgs | Should -Be @('pike-todo plugin: already enabled (0.2.0)')
    }
}

Describe 'Add-ClaudeMarketplace' {
    BeforeEach {
        $script:Msgs = @()
        $script:Calls = @()
        Mock Write-Ok { $script:Msgs += $Msg }
        Mock Write-Info { }
        Mock Write-Fail { $script:Msgs += "FAIL: $Msg" }
        Mock Get-ClaudeCommand { 'claude' }
        Mock Invoke-WithGitHubHttps { & $Script }
        Mock Invoke-Quiet { $script:Calls += $Block.ToString(); $global:LASTEXITCODE = 0 }
    }

    It '登録済みなら add しない' {
        Mock Get-ClaudeMarketplaceName { @('acme') }
        Add-ClaudeMarketplace -Repo 'acme/plugins' -Name 'acme'
        $script:Calls | Should -BeNullOrEmpty
        $script:Msgs | Should -Be @('acme marketplace: already added')
    }

    It '名前がハイフンの手前まで一致する別の marketplace しか無ければ add する' {
        Mock Get-ClaudeMarketplaceName { @('acme-tools') }
        Add-ClaudeMarketplace -Repo 'acme/plugins' -Name 'acme'
        ($script:Calls -join "`n") | Should -Match 'marketplace add'
        $script:Msgs | Should -Be @('acme marketplace: added')
    }

    It '登録済みが無ければ add する' {
        # --json は利用者が add したものだけを返す。組込みや From claude.ai: の項目では判定しない。
        Mock Get-ClaudeMarketplaceName { @() }
        Add-ClaudeMarketplace -Repo 'acme/plugins' -Name 'acme'
        ($script:Calls -join "`n") | Should -Match 'marketplace add'
    }
}

Describe 'Get-ClaudeVersion' {
    # claude の有無の判断点は Get-ClaudeCommand (実体解決) であって Test-Cmd ではない —
    # あちらは種別を絞らない Get-Command なので、同名の関数・エイリアスがあると未導入でも
    # $true になる。
    It '"2.1.220 (Claude Code)" から版だけを取り出す' {
        Mock Get-ClaudeCommand { 'claude' }
        Mock Invoke-Quiet { "2.1.220 (Claude Code)`r`n" }
        Get-ClaudeVersion | Should -Be '2.1.220'
    }

    It 'claude 未導入なら空文字 (呼びに行かない)' {
        Mock Get-ClaudeCommand { $null }
        Mock Invoke-Quiet { '2.1.220 (Claude Code)' }
        Get-ClaudeVersion | Should -BeNullOrEmpty
        Should -Invoke Invoke-Quiet -Times 0
    }

    It '取得失敗 (空出力) は空文字' {
        Mock Get-ClaudeCommand { 'claude' }
        Mock Invoke-Quiet { '' }
        Get-ClaudeVersion | Should -BeNullOrEmpty
    }

    It '版に見える文字列が無ければ 1 行目をそのまま返す' {
        Mock Get-ClaudeCommand { 'claude' }
        Mock Invoke-Quiet { "unknown`n" }
        Get-ClaudeVersion | Should -Be 'unknown'
    }
}

Describe 'Show-ClaudePlugins' {
    BeforeEach {
        Mock Test-ClaudeInstalled { $true }
        Mock Get-ClaudePluginList { $script:List }
        $script:Rows = @()
        Mock Write-Status { $script:Rows += $Label }
    }

    It '既定は claude 行の 1 段下 (2 スペース) に並べる' {
        Show-ClaudePlugins
        $script:Rows | Should -Be @('  pike-todo', '  codex')
    }

    It 'Indent を渡すとその深さで並べる (config dir 行を挟む消費側向け)' {
        Show-ClaudePlugins -Indent '    '
        $script:Rows | Should -Be @('    pike-todo', '    codex')
    }

    It '取得失敗の SKIP 行にも Indent が効く' {
        Mock Get-ClaudePluginList { '' }
        Show-ClaudePlugins -Indent '    '
        $script:Rows | Should -Be @('    (plugins)')
    }
}

Describe 'Remove-ClaudeSessionPluginSection' {
    BeforeAll {
        $script:Installed = @"
Installed plugins:

  ❯ codex@openai-codex
    Version: 1.0.6
    Scope: user
    Status: ✔ enabled
"@
        $script:Session = @"
Session-only plugins (--plugin-dir / --plugin-url):

  ❯ editor-mod@inline
    Version: 0.1.0
    Path: C:\mods\editor-mod
    Status: ✔ loaded
"@
    }

    It '導入済みの節を残し、セッション限定の節を落とす' {
        $out = Remove-ClaudeSessionPluginSection ($script:Installed + "`n`n" + $script:Session)
        $out | Should -Match 'codex@openai-codex'
        $out | Should -Not -Match 'editor-mod'
        $out | Should -Not -Match 'loaded'
    }

    It '導入済みが 0 件でセッション限定の節だけのときは何も残さない' {
        (Remove-ClaudeSessionPluginSection $script:Session).Trim() | Should -BeNullOrEmpty
    }

    It 'セッション限定の節の後ろに別の節が続けば、そちらは残す' {
        $out = Remove-ClaudeSessionPluginSection ($script:Session + "`n`n" + $script:Installed)
        $out | Should -Match 'codex@openai-codex'
        $out | Should -Not -Match 'editor-mod'
    }

    It 'CRLF の出力でも同じ結果になる' {
        $crlf = ($script:Installed + "`n`n" + $script:Session) -replace "`r?`n", "`r`n"
        Remove-ClaudeSessionPluginSection $crlf | Should -Not -Match 'editor-mod'
    }

    It 'セッション限定の節が無ければ行を削らない' {
        $out = Remove-ClaudeSessionPluginSection $script:Installed
        ($out -split "`n").Count | Should -Be ($script:Installed -split "`r?`n").Count
    }
}

Describe 'Remove-ClaudeBuiltinPlugin' {
    BeforeAll {
        $script:Installed = @"
Installed plugins:

  ❯ codex@openai-codex
    Version: 1.0.6
    Scope: user
    Status: ✔ enabled
"@
        $script:Builtin = @"
Built-in plugins:

  ❯ cc-plugin-privacy@builtin
    Status: ✔ enabled

  ❯ cc-plugin-you-should-know@builtin
    Status: ✘ disabled
"@
    }

    It '組込みの項目を Status 行ごと落とし、導入済みを残す' {
        $out = Remove-ClaudeBuiltinPlugin ($script:Installed + "`n`n" + $script:Builtin)
        $out | Should -Match 'codex@openai-codex'
        $out | Should -Match 'enabled'
        $out | Should -Not -Match 'cc-plugin'
        $out | Should -Not -Match 'disabled'
    }

    It '組込みの後ろに別の節が続けば、そちらは残す' {
        $out = Remove-ClaudeBuiltinPlugin ($script:Builtin + "`n`n" + $script:Installed)
        $out | Should -Match 'Installed plugins:'
        $out | Should -Match 'codex@openai-codex'
        $out | Should -Not -Match 'cc-plugin'
    }

    It '同じ節の中で組込みの後ろに並ぶ項目は残す' {
        $out = Remove-ClaudeBuiltinPlugin "  ❯ a@builtin`n    Status: x`n  ❯ b@acme`n    Status: y"
        $out | Should -Be "  ❯ b@acme`n    Status: y"
    }

    It 'CRLF の出力でも同じ結果になる' {
        $lf = ($script:Installed + "`n`n" + $script:Builtin) -replace "`r?`n", "`n"
        $out = Remove-ClaudeBuiltinPlugin ($lf -replace "`n", "`r`n")
        $out | Should -Be (Remove-ClaudeBuiltinPlugin $lf)
        $out | Should -Match 'codex@openai-codex'
    }

    It '名前に builtin を含むだけのプラグインは落とさない' {
        Remove-ClaudeBuiltinPlugin '  ❯ builtin-tools@acme' | Should -Match 'builtin-tools@acme'
    }
}

Describe 'Get-ClaudePluginList' {
    It 'セッション限定の節と組込みプラグインを除いて返す' {
        Mock Get-ClaudeCommand { 'claude' }
        Mock Invoke-Quiet { @"
Installed plugins:

  ❯ codex@openai-codex
    Version: 1.0.6
    Status: ✔ enabled

Session-only plugins (--plugin-dir / --plugin-url):

  ❯ editor-mod@inline
    Version: 0.1.0
    Status: ✔ loaded

Built-in plugins:

  ❯ cc-plugin-privacy@builtin
    Status: ✔ enabled
"@ }
        $out = Get-ClaudePluginList
        $out | Should -Match 'codex@openai-codex'
        $out | Should -Not -Match 'editor-mod'
        $out | Should -Not -Match 'cc-plugin-privacy'
    }

    It '取得失敗 (空出力) は空文字' {
        Mock Get-ClaudeCommand { 'claude' }
        Mock Invoke-Quiet { '' }
        Get-ClaudePluginList | Should -Be ''
    }

    It 'claude 不在なら空文字' {
        Mock Get-ClaudeCommand { $null }
        Get-ClaudePluginList | Should -Be ''
    }
}

Describe 'Get-ClaudePluginName' {
    It '--json の id から名前を返し、scope が session のものと組込み (@builtin) は除く' {
        Mock Get-ClaudeCommand { 'claude' }
        Mock Invoke-Quiet { $global:LASTEXITCODE = 0; @"
[
  { "id": "codex@openai-codex", "version": "1.0.6", "scope": "user", "enabled": true },
  { "id": "gopls-lsp@claude-plugins-official", "version": "1.0.0", "scope": "project", "enabled": true },
  { "id": "editor-mod@inline", "version": "0.1.0", "scope": "session", "enabled": true },
  { "id": "cc-plugin-privacy@builtin", "version": "unknown", "scope": "user", "enabled": true }
]
"@ } -ParameterFilter { $Block.ToString() -match '--json' }
        Get-ClaudePluginName | Should -Be @('codex', 'gopls-lsp')
    }

    It '--json が失敗したら (古い CLI) 表示用の出力の ❯ 行から拾う' {
        Mock Get-ClaudeCommand { 'claude' }
        Mock Invoke-Quiet { $global:LASTEXITCODE = 1; '' } -ParameterFilter { $Block.ToString() -match '--json' }
        Mock Invoke-Quiet { $global:LASTEXITCODE = 0; @"
Installed plugins:

  ❯ codex@openai-codex
    Version: 1.0.6

Session-only plugins (--plugin-dir / --plugin-url):

  ❯ editor-mod@inline
    Version: 0.1.0

Built-in plugins:

  ❯ cc-plugin-privacy@builtin
    Status: ✔ enabled
"@ } -ParameterFilter { $Block.ToString() -notmatch '--json' }
        Get-ClaudePluginName | Should -Be @('codex')
    }

    It '--json が終了コード 0 でも JSON として読めなければ表示用の出力から拾う (例外で止めない)' {
        Mock Get-ClaudeCommand { 'claude' }
        Mock Invoke-Quiet { $global:LASTEXITCODE = 0; "Update available`n[{`"id`": `"codex@openai-codex`"}]" } -ParameterFilter { $Block.ToString() -match '--json' }
        Mock Invoke-Quiet { $global:LASTEXITCODE = 0; "  ❯ codex@openai-codex`n    Version: 1.0.6`n" } -ParameterFilter { $Block.ToString() -notmatch '--json' }
        Get-ClaudePluginName | Should -Be @('codex')
    }

    It '--json が空の配列なら表示用の出力を見に行かない' {
        Mock Get-ClaudeCommand { 'claude' }
        Mock Invoke-Quiet { $global:LASTEXITCODE = 0; '[]' } -ParameterFilter { $Block.ToString() -match '--json' }
        Mock Invoke-Quiet { $global:LASTEXITCODE = 0; "  ❯ codex@openai-codex`n" } -ParameterFilter { $Block.ToString() -notmatch '--json' }
        Get-ClaudePluginName | Should -BeNullOrEmpty
        Should -Invoke Invoke-Quiet -Times 0 -Exactly -ParameterFilter { $Block.ToString() -notmatch '--json' }
    }

    It 'claude 不在なら空を返す' {
        Mock Get-ClaudeCommand { $null }
        Get-ClaudePluginName | Should -BeNullOrEmpty
    }
}

Describe 'Get-ClaudeCommand / Test-ClaudeInstalled' {
    It '実体を引けなければ未導入と判定する' {
        # 対話プロファイルが claude をラップしている環境では、ベア名解決だと CLI 呼び出しが
        # 関数へ乗っ取られ、Test-Cmd も $true を返してしまう。実体だけを見ることを確かめる。
        Mock Get-Command { $null } -ParameterFilter { $Name -eq 'claude' }
        Get-ClaudeCommand | Should -BeNullOrEmpty
        Test-ClaudeInstalled | Should -BeFalse
    }

    It '実体を引ければ導入済みと判定する' {
        Mock Get-Command { 'C:\bin\claude.cmd' } -ParameterFilter { $Name -eq 'claude' }
        Test-ClaudeInstalled | Should -BeTrue
    }
}

Describe 'config dir の切り替え' {
    AfterEach { Remove-Item Env:CLAUDE_CONFIG_DIR -ErrorAction SilentlyContinue }

    It '空文字は「未設定に戻す」(既定 dir を明示設定しない)' {
        $env:CLAUDE_CONFIG_DIR = 'C:\tmp\cfg'
        Set-ClaudeConfigDir ''
        (Test-Path Env:CLAUDE_CONFIG_DIR) | Should -BeFalse
    }

    It '値を渡すと被せる' {
        Set-ClaudeConfigDir 'C:\tmp\cfg'
        $env:CLAUDE_CONFIG_DIR | Should -Be 'C:\tmp\cfg'
    }

    It '空文字の config dir は既定 dir を指す' {
        Get-ClaudeConfigPath '' | Should -Be (Join-Path $HOME '.claude')
        Get-ClaudeConfigPath 'C:\tmp\cfg' | Should -Be 'C:\tmp\cfg'
    }

    It 'Invoke-WithClaudeConfigDir は実行後に呼び出し元の値へ戻す' {
        $env:CLAUDE_CONFIG_DIR = 'C:\tmp\outer'
        $seen = Invoke-WithClaudeConfigDir -ConfigDir 'C:\tmp\inner' -Script { $env:CLAUDE_CONFIG_DIR }
        $seen | Should -Be 'C:\tmp\inner'
        $env:CLAUDE_CONFIG_DIR | Should -Be 'C:\tmp\outer'
    }

    It 'Invoke-WithClaudeConfigDir は未設定だった環境を未設定へ戻す' {
        Remove-Item Env:CLAUDE_CONFIG_DIR -ErrorAction SilentlyContinue
        Invoke-WithClaudeConfigDir -ConfigDir 'C:\tmp\inner' -Script { } | Out-Null
        (Test-Path Env:CLAUDE_CONFIG_DIR) | Should -BeFalse
    }
}

Describe 'Install-ClaudeCode' {
    BeforeEach {
        $script:Ok = @()
        Mock Write-Ok { $script:Ok += $Msg }
        Mock Write-Info { }
        Mock Write-Fail { $script:Ok += "FAIL: $Msg" }
        Mock Write-Warn { $script:Ok += "WARN: $Msg" }
        # 既定は claude 未実行 (npm フォールバックが走れる状態)。
        Mock Get-ClaudeProcess { @() }
        # update / npm は呼ばない。$LASTEXITCODE を 0 にして npm フォールバックへ落ちないようにする。
        Mock Invoke-Quiet { $global:LASTEXITCODE = 0 }
        Mock npm { $global:LASTEXITCODE = 0 }
    }

    It '版が上がれば updated (old -> new) を報告する' {
        Mock Get-ClaudeCommand { 'claude' }
        Mock Test-Cmd { $true }   # npm あり
        $script:n = 0
        Mock Get-ClaudeVersion { $script:n++; if ($script:n -eq 1) { '2.1.195' } else { '2.1.220' } }
        Install-ClaudeCode
        $script:Ok | Should -Be @('Claude Code: updated (2.1.195 -> 2.1.220)')
    }

    It '版が変わらなければ already installed (版) を報告する' {
        Mock Get-ClaudeCommand { 'claude' }
        Mock Test-Cmd { $true }   # npm あり
        Mock Get-ClaudeVersion { '2.1.220' }
        Install-ClaudeCode
        $script:Ok | Should -Be @('Claude Code: already installed (2.1.220)')
    }

    It 'claude update が失敗したら npm でグローバル更新する' {
        Mock Get-ClaudeCommand { 'claude' }
        Mock Test-Cmd { $true }   # npm あり
        Mock Invoke-Quiet { $global:LASTEXITCODE = 1 }
        Mock Get-ClaudeVersion { '2.1.220' }
        Install-ClaudeCode
        Should -Invoke npm -Times 1
    }

    It 'claude 実行中は npm フォールバックを走らせず警告する' {
        # npm はグローバル更新の前に既存パッケージを退避コピーするため、実行中の
        # claude.exe があると EBUSY で必ず落ちる。生のエラーを出さずスキップする。
        Mock Get-ClaudeCommand { 'claude' }
        Mock Test-Cmd { $true }   # npm あり
        Mock Invoke-Quiet { $global:LASTEXITCODE = 1 }
        Mock Get-ClaudeVersion { '2.1.220' }
        Mock Get-ClaudeProcess { @('proc1', 'proc2') }
        Install-ClaudeCode
        Should -Invoke npm -Times 0
        $script:Ok[0] | Should -BeLike 'WARN: Claude Code: 実行中 (2 プロセス)*'
    }

    It '未導入からの導入は installed (版) を報告する' {
        Mock Get-ClaudeCommand { $null }   # claude 無し
        Mock Test-Cmd { $true }            # npm あり
        Mock Get-ClaudeVersion { '2.1.220' }
        Install-ClaudeCode
        Should -Invoke npm -Times 1
        $script:Ok | Should -Be @('Claude Code: installed (2.1.220)')
    }
}

Describe 'Get-ClaudeMarketplaceName' {
    It '--json の name を返す' {
        Mock Get-ClaudeCommand { 'claude' }
        Mock Invoke-Quiet { $global:LASTEXITCODE = 0; @"
[
  { "name": "claude-plugins-official", "source": "github", "repo": "anthropics/claude-plugins-official" },
  { "name": "openai-codex", "source": "github", "repo": "openai/codex-plugin-cc" }
]
"@ } -ParameterFilter { $Block.ToString() -match '--json' }
        Get-ClaudeMarketplaceName | Should -Be @('claude-plugins-official', 'openai-codex')
    }

    It '--json が失敗したら (古い CLI) 表示用の出力の ❯ 行から拾う' {
        Mock Get-ClaudeCommand { 'claude' }
        Mock Invoke-Quiet { $global:LASTEXITCODE = 1; '' } -ParameterFilter { $Block.ToString() -match '--json' }
        Mock Invoke-Quiet { $global:LASTEXITCODE = 0; @"
Configured marketplaces:

  ❯ claude-plugins-official
    Source: GitHub (anthropics/claude-plugins-official)

  ❯ openai-codex
    Source: GitHub (openai/codex-plugin-cc)
"@ } -ParameterFilter { $Block.ToString() -notmatch '--json' }
        Get-ClaudeMarketplaceName | Should -Be @('claude-plugins-official', 'openai-codex')
    }

    It '--json が JSON として読めなければ表示用の出力から拾う (例外で止めない)' {
        Mock Get-ClaudeCommand { 'claude' }
        Mock Invoke-Quiet { $global:LASTEXITCODE = 0; "Update available`n[" } -ParameterFilter { $Block.ToString() -match '--json' }
        Mock Invoke-Quiet { $global:LASTEXITCODE = 0; "  ❯ acme`n    Source: GitHub (acme/plugins)`n" }
        Get-ClaudeMarketplaceName | Should -Be @('acme')
    }

    It 'claude 不在なら空を返す' {
        Mock Get-ClaudeCommand { $null }
        Get-ClaudeMarketplaceName | Should -BeNullOrEmpty
    }
}

Describe 'Show-ClaudeMarketplaces' {
    BeforeEach {
        $script:Rows = @()
        Mock Write-Status { $script:Rows += ("{0}|{1}|{2}" -f $Label, $Status, $Detail) }
        Mock Test-ClaudeInstalled { $true }
        Mock Get-ClaudeCommand { 'claude' }
    }

    It '宣言した marketplace が登録されていれば OK' {
        Mock Invoke-Quiet { "  ❯ openai-codex`n    Source: GitHub (openai/codex-plugin-cc)`n" }
        Show-ClaudeMarketplaces -Marketplaces @(@{ Repo = 'openai/codex-plugin-cc'; Name = 'openai-codex' })
        $script:Rows[0] | Should -BeLike '*mkt:openai-codex|OK|openai/codex-plugin-cc'
    }

    # marketplace が消えてもプラグインは enabled のまま残るので、ここで気付けることが要点。
    It '登録が無ければ WARN で名指しする' {
        Mock Invoke-Quiet { "  ❯ other`n    Source: GitHub (foo/bar)`n" }
        Show-ClaudeMarketplaces -Marketplaces @(@{ Repo = 'kan/pike'; Name = 'pike' })
        $script:Rows[0] | Should -BeLike '*mkt:pike|WARN|未登録 (kan/pike)*'
    }

    It '部分一致では登録済みと誤判定しない' {
        Mock Invoke-Quiet { "  ❯ baz`n    Source: GitHub (foo/bar-baz)`n" }
        Show-ClaudeMarketplaces -Marketplaces @(@{ Repo = 'foo/bar'; Name = 'bar' })
        $script:Rows[0] | Should -BeLike '*|WARN|*'
    }

    # 参照先は合っているのに表示名が違う状態。doctor が緑だと、Add-ClaudeMarketplace (Name で
    # 判定) が毎回 add をやり直し、plugin@<Name> も解決できないことに気付けない。
    It 'Repo は一致するが表示名が宣言と違えば WARN' {
        Mock Invoke-Quiet { "  ❯ renamed`n    Source: GitHub (openai/codex-plugin-cc)`n" }
        Show-ClaudeMarketplaces -Marketplaces @(@{ Repo = 'openai/codex-plugin-cc'; Name = 'openai-codex' })
        $script:Rows[0] | Should -BeLike '*mkt:openai-codex|WARN|*表示名が宣言と違う*登録名: renamed*'
    }

    It '一覧が取れなければ SKIP 行だけ出す' {
        Mock Invoke-Quiet { '' }
        Show-ClaudeMarketplaces -Marketplaces @(@{ Repo = 'foo/bar'; Name = 'bar' })
        $script:Rows | Should -HaveCount 1
        $script:Rows[0] | Should -BeLike '*(marketplaces)|SKIP|*'
    }

    # 宣言を空にした瞬間に doctor ごと落ちないこと (Mandatory だと空配列でバインドが失敗する)。
    It '宣言が空なら黙って何もしない' {
        Mock Invoke-Quiet { '' }
        { Show-ClaudeMarketplaces -Marketplaces @() } | Should -Not -Throw
        { Show-ClaudeMarketplaces } | Should -Not -Throw
        $script:Rows | Should -BeNullOrEmpty
    }
}

Describe 'Get-ClaudeFailureReason' {
    # claude は進捗と結果を同じ行に吐くので、✘ より前の断片は理由ではない。
    It '進捗の断片を落として ✘ 以降を理由にする' {
        Get-ClaudeFailureReason 'Updating marketplace: pike...✘ Failed to update: gone' |
            Should -Be 'Failed to update: gone'
    }

    It 'マーカーが無い書式でも壊れず 1 行に潰す' {
        Get-ClaudeFailureReason "error: cannot reach`n  the registry" |
            Should -Be 'error: cannot reach the registry'
    }

    It '長すぎる理由は Max で切る' {
        Get-ClaudeFailureReason -Output 'aaaaaaaaaa' -Max 4 | Should -Be 'aaaa…'
    }
}

Describe 'Update-ClaudeMarketplace' {
    BeforeEach {
        $script:Msgs = @()
        Mock Write-Ok { $script:Msgs += $Msg }
        Mock Write-Info { }
        Mock Write-Fail { $script:Msgs += "FAIL: $Msg" }
        Mock Write-Warn { $script:Msgs += "WARN: $Msg" }
        Mock Get-ClaudeCommand { 'claude' }
        Mock Invoke-WithGitHubHttps { & $Script }
    }

    It '全体更新が成功すればそれだけで終わる (名前ごとの再実行はしない)' {
        Mock Invoke-Quiet { $global:LASTEXITCODE = 0; '' }
        Mock Get-ClaudeMarketplaceName { @('acme') }
        Update-ClaudeMarketplace
        Should -Invoke Get-ClaudeMarketplaceName -Times 0
        $script:Msgs | Should -Be @('Claude marketplaces: updated')
    }

    # 全体の非 0 は「どれかが壊れている」しか言わない。名指しできることが要点。
    # 2 件返して片方だけ失敗させ、途中で break / return せず全件回ることも同時に見る。
    It '全体更新が失敗したら名前ごとに引き直して壊れたものだけを名指しする' {
        Mock Get-ClaudeMarketplaceName { @('ok-one', 'broken-one') }
        # 呼び出し順で作り分ける (1 回目 = 全体更新、2 回目 = ok-one、3 回目 = broken-one)。
        # スクリプトブロックの本文には名前が現れない (`$Name` のまま) ので引数では分けられない。
        $script:Call = 0
        Mock Invoke-Quiet {
            $script:Call++
            if ($script:Call -eq 2) { $global:LASTEXITCODE = 0; return '' }
            $global:LASTEXITCODE = 1
            'Updating marketplace...✘ Failed to refresh: gone'
        }
        Update-ClaudeMarketplace
        $joined = $script:Msgs -join ' '
        $joined | Should -BeLike '*ok-one marketplace: updated*'
        $joined | Should -BeLike '*broken-one marketplace: update failed (Failed to refresh: gone)*'
    }

    # claude が無言で落ちると理由が空になる。空の括弧にすると、理由を出す前より情報が減る。
    It '理由が取れないときは従来の案内へフォールバックする' {
        Mock Get-ClaudeMarketplaceName { @() }
        Mock Invoke-Quiet { $global:LASTEXITCODE = 1; '' }
        Update-ClaudeMarketplace
        ($script:Msgs -join ' ') | Should -BeLike '*update failed (既存の clone のまま続行します*'
    }

    It '-Name の失敗は理由付きで警告する' {
        Mock Invoke-Quiet { $global:LASTEXITCODE = 1; "Updating marketplace: acme...✘ Failed to refresh marketplace 'acme': gone" }
        Update-ClaudeMarketplace -Name acme
        $script:Msgs | Should -Be @("WARN: acme marketplace: update failed (Failed to refresh marketplace 'acme': gone)")
    }

    It '-Name の成功は updated を報告する' {
        Mock Invoke-Quiet { $global:LASTEXITCODE = 0; '' }
        Update-ClaudeMarketplace -Name acme
        $script:Msgs | Should -Be @('acme marketplace: updated')
    }

    # PowerShell は代入されなかった戻り値をそのまま出力に流す。利用側 (dotfiles-win の
    # Claude 節) は戻り値を捨てて呼ぶので、真偽値を返すとコンソールに True / False が漏れる。
    It '呼び出し側へ値を返さない (コンソールへ漏らさない)' {
        Mock Invoke-Quiet { $global:LASTEXITCODE = 0; '' }
        Mock Get-ClaudeMarketplaceName { @() }
        (Update-ClaudeMarketplace) | Should -BeNullOrEmpty
        (Update-ClaudeMarketplace -Name acme) | Should -BeNullOrEmpty
    }
}
