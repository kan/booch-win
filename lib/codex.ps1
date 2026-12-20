#Requires -Version 5.1
#
# lib/codex.ps1: 機構 — Codex CLI (公式インストーラー) の導入、共有デーモンの版合わせ、config.toml の更新
#
# dotfiles-win.ps1 から dot-source される。最新版の確認に使う repo ($CodexRepo) は
# config。GitHub 最新タグ取得は lib/github.ps1。
#
# 導入は公式インストーラー (install.ps1) に任せる。Codex CLI は codex.exe 単体では
# 動かず、同じリリースの付随物 (codex-code-mode-host.exe / rg.exe /
# codex-command-runner.exe / codex-windows-sandbox-setup.exe) を決まった配置で要する。
# インストーラーはそれらをパッケージごと %CODEX_HOME%\packages\standalone へ展開し
# (SHA256 検証つき)、見える bin dir (既定 %LOCALAPPDATA%\Programs\OpenAI\Codex\bin) を
# junction で張り、User PATH に足す。
#
# **install.ps1 は、入れる版のタグ (rust-v<版>) の GitHub Releases の資産から取り、Releases API の
# digest で照合してから実行する**。転送中の改ざんは検出できるが、上流のアカウント侵害は検出
# できない。取得したスクリプトをそのまま実行するので、digest が無いときも中断する。
# chatgpt.com/codex/install.ps1 も同じ中身を配っているが、こちらは照合する値が無い。
# インストーラーを使わず資産を直接配置する方式は採らない: インストーラーは排他ロック、展開後の
# 検査、codex 本体の自動更新と共有する記録 (selection-history / auto-update-version) まで持っており、
# 写すと上流の変更に追従し損ねたときに codex 本体と食い違う (kan/booch#25 と同じ判断)。
# 依存: Invoke-Download / Get-EffectiveTimeout (lib/download.ps1)、Get-GitHubReleaseAssetDigest /
# Get-GitHubLatestReleaseTag (lib/github.ps1)、Update-SessionPath (lib/winget.ps1)、
# Get-VersionNumber (lib/doctor.ps1)、Test-IsElevated (lib/system.ps1)。
# entry が全 lib をまとめて dot-source する。
#
# テスト用の継ぎ目 (seam):
#   Save-CodexInstaller        install.ps1 の取得と照合 (ネットワーク)
#   Invoke-CodexInstaller      install.ps1 を子プロセスで実行し終了コードを返す
#   Get-CodexVersionOutput     指定した codex.exe の --version 出力
#   Invoke-CodexDaemonCommand  codex.exe の app-server daemon <Command> の標準出力

# GitHub のタグ (rust-vX.Y.Z / vX.Y.Z) を、codex --version とインストーラーの -Release が使う素の版にする。
function ConvertTo-CodexVersion {
    param([string]$Tag)
    return ($Tag -replace '^rust-v', '' -replace '^v', '')
}

# インストーラーが codex.exe を置く見える bin dir。install.ps1 と同じく
# CODEX_INSTALL_DIR を優先し、無ければ既定の場所を返す。
function Get-CodexBinDir {
    if (-not [string]::IsNullOrWhiteSpace($env:CODEX_INSTALL_DIR)) {
        return $env:CODEX_INSTALL_DIR
    }
    return (Join-Path $env:LOCALAPPDATA 'Programs\OpenAI\Codex\bin')
}

# インストーラーがパッケージを置くディレクトリ (releases\ と current を持つ)。
function Get-CodexStandaloneDir {
    $codexHome = if ([string]::IsNullOrWhiteSpace($env:CODEX_HOME)) { Join-Path $env:USERPROFILE '.codex' } else { $env:CODEX_HOME }
    return (Join-Path $codexHome 'packages\standalone')
}

# current (junction) が指す版ディレクトリの名前 (<版>-<target>)。current が無ければ空。
function Get-CodexCurrentReleaseName {
    $current = Join-Path (Get-CodexStandaloneDir) 'current'
    if (-not (Test-Path -LiteralPath $current)) { return '' }
    $target = @((Get-Item -LiteralPath $current -Force).Target) | Select-Object -First 1
    if (-not $target) { return '' }
    return (Split-Path -Leaf ([string]$target).TrimEnd('\', '/'))
}

# current と $Keep (直前の版の名前) 以外の版ディレクトリを削除する。インストーラーは古い版を
# 消さない (1 版あたり数百 MB)。booch はこの削除をやめてインストーラーに任せたが、それは
# install.sh が古い版を自分で消すからで、install.ps1 は消さない (0.167.0 で確認)。
# 直前の版を残すのは、更新前から動いている codex のセッションが自分の版の付随ファイルを
# 使い続けるため。比較は名前で行う (パスの表記揺れで current を消さない)。
# 作業中の .staging.* はインストーラー自身が掃除するので触らない。
# 使用中の版は残す。Remove-Item -Recurse は消せるファイルから消していき、実行中の exe で止まるので、
# そのまま消すと付随ファイルだけが消えた壊れた版が残る。そこで 2 段に分ける。(1) 古い版の
# ディレクトリ名を .booch-old.* に変える (実行中の exe を含むディレクトリは名前を変えられないので、
# 使用中の版はここで残る)。(2) .booch-old.* を消す (前回消しきれなかった分もここで消し直す)。
function Remove-CodexOldRelease {
    param([string]$Keep = '')
    $current = Get-CodexCurrentReleaseName
    if (-not $current) { return }
    $releases = Join-Path (Get-CodexStandaloneDir) 'releases'
    if (-not (Test-Path -LiteralPath $releases -PathType Container)) { return }
    $trashPrefix = '.booch-old.'
    $old = Get-ChildItem -LiteralPath $releases -Directory -Force |
        Where-Object { -not $_.Name.StartsWith('.') -and $_.Name -ne $current -and $_.Name -ne $Keep }
    foreach ($dir in $old) {
        try {
            Rename-Item -LiteralPath $dir.FullName -NewName ($trashPrefix + $dir.Name) -ErrorAction Stop
        } catch {
            Write-Warn "codex: 使用中のため古い版を残す ($($dir.FullName))"
        }
    }
    foreach ($dir in Get-ChildItem -LiteralPath $releases -Directory -Force -Filter "$trashPrefix*") {
        try {
            Remove-Item -LiteralPath $dir.FullName -Recurse -Force -ErrorAction Stop
        } catch {
            Write-Warn "codex: 古い版を削除できない ($($dir.FullName)): $_"
        }
    }
}

# 以前の booch-win (単一バイナリ方式) が codex.exe を置いていた場所。
function Get-LegacyCodexPath {
    return (Join-Path $HOME '.local\bin\codex.exe')
}

# 版 $Version (x.y.z) のタグの install.ps1 を $OutFile へ取り、digest で照合する。照合できない
# (API の失敗、digest が無い) とき、取得に失敗したとき、一致しないときは throw し、取得した
# ファイルを残さない。install.ps1 を資産に持たない古い版や、digest の付いていない古い版は取れない。
function Save-CodexInstaller {
    param(
        [Parameter(Mandatory)][string]$OutFile,
        [Parameter(Mandatory)][string]$Version
    )
    # 版はタグと URL の組み立てに使うので、形を確かめてから使う (プレリリースの -alpha.1 等は通す)。
    if ($Version -notmatch '^\d+\.\d+\.\d+(-[0-9A-Za-z.]+)?$') {
        throw "codex: 版の形が不正 ('$Version')。x.y.z を渡す"
    }
    $tag = "rust-v$Version"
    try {
        $want = Get-GitHubReleaseAssetDigest -Repo 'openai/codex' -Tag $tag -Name 'install.ps1'
    } catch {
        throw "codex: $tag の install.ps1 の digest を取得できないため、照合できず中断する: $_"
    }
    if (-not $want) {
        throw "codex: $tag の install.ps1 に digest が無いため、照合できず中断する"
    }
    try {
        Invoke-Download -Uri "https://github.com/openai/codex/releases/download/$tag/install.ps1" -OutFile $OutFile `
            -TimeoutSec (Get-EffectiveTimeout $Script:JobTimeoutSec)
        $actual = (Get-FileHash -LiteralPath $OutFile -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actual -ne $want) {
            throw "codex: $tag の install.ps1 が digest と一致しない (want $want, got $actual)"
        }
    } catch {
        # 途中まで書かれたファイルや照合に通らなかったファイルを残さない。
        Remove-Item -LiteralPath $OutFile -Force -ErrorAction SilentlyContinue
        throw
    }
}

# install.ps1 を子プロセスで実行し、終了コードを返す。
# 子プロセスにするのは、install.ps1 が StrictMode / $ErrorActionPreference を書き換え、
# 失敗時に exit するため (dot-source や & で呼ぶと呼び出し側のセッションを巻き込む)。
# CODEX_NON_INTERACTIVE=1 で「今すぐ起動するか」等の確認を抑止する (無人実行で
# Read-Host に止まらないように)。環境変数は子へ継承させた後に元へ戻す。
function Invoke-CodexInstaller {
    param(
        [Parameter(Mandatory)][string]$ScriptPath,
        [Parameter(Mandatory)][string]$Release
    )
    # 今動いている PowerShell と同じ実行ファイルを使う。ISE などコンソール以外のホストは
    # -File を受け付けないので、そのときは Windows PowerShell で起動する。
    $shell = (Get-Process -Id $PID).Path
    if ([IO.Path]::GetFileNameWithoutExtension($shell) -notin @('pwsh', 'powershell')) {
        $shell = 'powershell.exe'
    }
    $prev = $env:CODEX_NON_INTERACTIVE
    $env:CODEX_NON_INTERACTIVE = '1'
    try {
        # 子の出力は画面へ流す。パイプラインに残すと戻り値 (終了コード) に混ざる。
        & $shell -NoProfile -ExecutionPolicy Bypass -File $ScriptPath -Release $Release | Out-Host
        return $LASTEXITCODE
    } finally {
        $env:CODEX_NON_INTERACTIVE = $prev
    }
}

function Get-CodexVersionOutput {
    param([Parameter(Mandatory)][string]$Path)
    # scriptblock から参照するためローカルへ移す (param を直接使うと解析器が未使用と誤検出する)。
    $exe = $Path
    try {
        $raw = Invoke-Quiet { & $exe --version 2>$null | Select-Object -First 1 }
    } catch {
        # 起動できない (壊れたバイナリ等) ときは版が取れないものとして扱う。
        return ''
    }
    if ($raw) { return ($raw -as [string]) }
    return ''
}

# 以前の booch-win が置いた単一バイナリ (~\.local\bin\codex.exe) を削除する。
# 残すと PATH の順によってはこちらが先に当たり、動かない単体の codex が起動し続ける。
# 消すのは通常ファイルで、--version が codex-cli を名乗るものだけ (別物を巻き込まない)。
# 削除したら $true を返す。
function Remove-LegacyCodexBinary {
    param([string]$Path = (Get-LegacyCodexPath))
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    $item = Get-Item -LiteralPath $Path -Force
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { return $false }
    $binExe = Join-Path (Get-CodexBinDir) 'codex.exe'
    if ($item.FullName.Equals([IO.Path]::GetFullPath($binExe), [System.StringComparison]::OrdinalIgnoreCase)) {
        return $false
    }
    if ((Get-CodexVersionOutput -Path $Path) -notmatch '^codex-cli\s') { return $false }
    Remove-Item -LiteralPath $Path -Force
    return $true
}

# 旧単一バイナリの削除を試み、結果を表示する。失敗 (実行中でロックされている等) は警告だけにする。
# Install-Codex もこれを呼ぶが、Install-Codex は版が最新と違うときにしか呼ばれないので、それだけでは
# 削除に一度失敗すると再試行されない。利用側は導入済みで Install-Codex を呼ばない回にこれを呼ぶ。
function Clear-LegacyCodexBinary {
    try {
        if (Remove-LegacyCodexBinary) {
            Write-Info "codex: 旧配置の単一バイナリを削除 ($(Get-LegacyCodexPath))"
        }
    } catch {
        Write-Warn "codex: 旧配置の単一バイナリを削除できない ($(Get-LegacyCodexPath)): $_"
    }
}

# Codex CLI を公式インストーラーで導入 / 更新する。$Version は x.y.z (rust-v / v 接頭辞可)
# か latest。インストーラーの latest は releases.openai.com で決まり、Get-CodexLatestVersion
# (GitHub) とずれることがあるので、版を比べてから入れる利用側はその版を渡す。
# install.ps1 は入れる版のタグから取る。latest のときは GitHub の最新タグのものを取り、
# インストーラーには latest を渡す (インストーラーは latest のときだけ auto-update-version を
# 書き、版を指定すると消すので、その動きを変えない)。
# 導入後は現セッションの PATH をレジストリから組み直し (インストーラーが User PATH に足した
# bin dir を、同じセッションの版の確認や doctor から見えるようにする)、直前の版より古い版と
# 旧単一バイナリを消す。
function Install-Codex {
    param([string]$Version = 'latest')
    $release = if ([string]::IsNullOrWhiteSpace($Version)) { 'latest' } else { ConvertTo-CodexVersion $Version }
    $installerVersion = $release
    if ($release -eq 'latest') {
        $installerVersion = Get-CodexLatestVersion -Repo 'openai/codex'
        if (-not $installerVersion) {
            throw 'codex: GitHub の最新タグを取得できないため、install.ps1 を取れない'
        }
    }
    $previous = Get-CodexCurrentReleaseName
    $tmpDir = Join-Path ([System.IO.Path]::GetTempPath()) ('codex-installer-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $tmpDir | Out-Null
    try {
        $installer = Join-Path $tmpDir 'install.ps1'
        Save-CodexInstaller -OutFile $installer -Version $installerVersion
        $code = Invoke-CodexInstaller -ScriptPath $installer -Release $release
        if ($code -ne 0) {
            throw "Codex installer failed (exit $code)"
        }
    } finally {
        Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    Update-SessionPath
    Remove-CodexOldRelease -Keep $previous
    # 旧バイナリの削除は導入の成否に含めない (実行中でロックされていると消せないが、導入自体は済んでいる)。
    Clear-LegacyCodexBinary
}

# インストーラーが導入した codex の版 (未導入なら空)。PATH 上の codex ではなく見える
# bin dir の codex.exe を見る。旧単一バイナリだけが残っている環境を「未導入」と判定し、
# 再導入 (= 移行) を走らせるため。
function Get-CodexInstalledVersion {
    $exe = Join-Path (Get-CodexBinDir) 'codex.exe'
    if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) { return '' }
    return (Get-VersionNumber (Get-CodexVersionOutput -Path $exe))
}

function Get-CodexLatestVersion {
    param([Parameter(Mandatory)][string]$Repo)
    $tag = Get-GitHubLatestReleaseTag -Repo $Repo
    if ($tag) {
        return (ConvertTo-CodexVersion $tag)
    }
    return ''
}

# インストーラーが置いた codex.exe で `app-server daemon <Command>` を上限時間つきで実行し、標準出力を
# 返す。失敗、タイムアウト、codex.exe が無いときは $null。応答しないデーモンで呼び出し側を止めない
# ため、Invoke-Quiet ではなく Process の WaitForExit で上限を付ける。
# 共有デーモン (app-server) は自分用の codex (%CODEX_HOME%\packages\app-server-daemon) で動くので、
# Install-Codex が CLI を更新しても、動いているデーモンは古い版のまま残る。
function Invoke-CodexDaemonCommand {
    param(
        [Parameter(Mandatory)][string]$Command,
        [int]$TimeoutSec = 5
    )
    $exe = Join-Path (Get-CodexBinDir) 'codex.exe'
    if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) { return $null }
    $proc = $null
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $exe
        $psi.Arguments = "app-server daemon $Command"
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true
        $proc = [System.Diagnostics.Process]::Start($psi)
        # 出力を先に読み始めないと、パイプが詰まって終了を待てなくなる。
        $stdout = $proc.StandardOutput.ReadToEndAsync()
        $null = $proc.StandardError.ReadToEndAsync()
        if (-not $proc.WaitForExit($TimeoutSec * 1000)) {
            try { $proc.Kill() } catch { Write-Verbose "codex daemon: 終了させられない: $_" }
            return $null
        }
        if ($proc.ExitCode -ne 0) { return $null }
        # 子孫がパイプを握ったままでも止まらないよう、読み取りの完了にも上限を付ける。
        if (-not $stdout.Wait(1000)) { return $null }
        return $stdout.Result
    } catch {
        return $null
    } finally {
        if ($proc) { $proc.Dispose() }
    }
}

# CLI とデーモンの版を @{ Cli; App; Drift } で返す。Drift はどちらの版も空でなく、両者が違うとき真。
# デーモンが止まっていれば `daemon version` が exit 1 になる (デーモンを起動しない) ので $null。
# 版が読めないときも $null。CLI は PATH 上ではなく、インストーラーが置いた codex.exe を使う。
function Get-CodexDaemonVersion {
    $raw = Invoke-CodexDaemonCommand -Command 'version'
    if (-not $raw) { return $null }
    try {
        $json = $raw | ConvertFrom-Json
    } catch {
        return $null
    }
    $cli = [string]$json.cliVersion
    $app = [string]$json.appServerVersion
    return [pscustomobject]@{ Cli = $cli; App = $app; Drift = [bool]($cli -and $app -and $cli -ne $app) }
}

# CLI とデーモンの版がずれていたら、y/N を聞いて `codex app-server daemon update` で入れ替える
# (実行中の作業が中断されうるので確認は省かない)。stop / start や restart では、デーモン用の codex が
# 入っていれば入れ直さないので版のずれは直らない。
# 昇格中は警告して何もしない (昇格したまま入れ替えるとデーモンが管理者権限で動く)。昇格した子で
# setup する利用側は、子が終わった後の非昇格の親から呼ぶこと。
function Sync-CodexDaemon {
    $v = Get-CodexDaemonVersion
    if (-not $v -or -not $v.Drift) { return }
    if (Test-IsElevated) {
        Write-Warn "codex daemon: CLI $($v.Cli) / デーモン $($v.App) (昇格中のため入れ替えない)"
        return
    }
    Write-Host ''
    Write-Host '--- Codex デーモン ---'
    Write-Warn "codex daemon: CLI $($v.Cli) / デーモン $($v.App) (版がずれています)"
    $r = Read-Host '  デーモンを入れ替えますか？ (Codex で実行中の作業は中断されます) [y/N]'
    if ($r -notmatch '^[Yy]') {
        Write-Info 'スキップしました (codex の /daemon か codex app-server daemon update で直せます)'
        return
    }
    $null = Invoke-CodexDaemonCommand -Command 'update' -TimeoutSec 120
    # 入れ替えた直後はデーモンが起動しきっておらず、版を読めないか、古いデーモンが答えることがある。
    for ($i = 0; $i -lt 5; $i++) {
        $v = Get-CodexDaemonVersion
        if ($v -and $v.App -and -not $v.Drift) { break }
        Start-Sleep -Seconds 1
    }
    if ($v -and $v.App -and -not $v.Drift) {
        Write-Ok "codex daemon: 入れ替えました ($($v.App))"
    } else {
        Write-Fail 'codex daemon: 入れ替えられませんでした (codex の /daemon を試してください)'
    }
}

# TOML のキーの表記をそろえる。引用符が要らない部分は外し、要る部分は "..." にする
# ("a" と 'a' と a はどれも a になる)。"a.b" は 1 つのキーで、a.b (a の下の b) とは別物なので、
# 引用符を残す。キーとして読めない文字列なら '' を返す。
function ConvertTo-TomlCanonicalKey {
    param([Parameter(Mandatory)][string]$Key)
    $segment = '"(?:\\.|[^"\\\n])*"|''[^''\n]*''|[A-Za-z0-9_-]+'
    if ($Key -notmatch "^(?:$segment)(?:[ \t]*\.[ \t]*(?:$segment))*\z") { return '' }
    # ConvertFrom-Json で戻さないのは、PS7 が日付に見える文字列を DateTime に変えるため。
    $decode = {
        param($m)
        $e = $m.Groups[1].Value
        switch -CaseSensitive ($e[0]) {
            'b' { return "`b" }
            't' { return "`t" }
            'n' { return "`n" }
            'f' { return "`f" }
            'r' { return "`r" }
            '"' { return '"' }
            '\' { return '\' }
        }
        if ($e.Length -eq 1) { return $m.Value }   # 知らないエスケープは残す
        try { return [char]::ConvertFromUtf32([Convert]::ToInt32($e.Substring(1), 16)) } catch { return $m.Value }
    }
    $names = foreach ($m in [regex]::Matches($Key, $segment)) {
        $name = $m.Value
        if ($name[0] -eq "'") {
            $name = $name.Substring(1, $name.Length - 2)
        } elseif ($name[0] -eq '"') {
            $name = [regex]::Replace($name.Substring(1, $name.Length - 2),
                '\\(u[0-9A-Fa-f]{4}|U[0-9A-Fa-f]{8}|.)', $decode)
        }
        if ($name -cmatch '^[A-Za-z0-9_-]+$') { $name; continue }
        $escaped = $name -replace '\\', '\\' -replace '"', '\"'
        '"' + [regex]::Replace($escaped, '[\x00-\x1f\x7f]', { param($c) '\u{0:x4}' -f [int][char]$c.Value }) + '"'
    }
    return ($names -join '.')
}

# TOML の値が終わる行の末尾の位置 (改行の手前) を返す。$Start は値の先頭。括弧と複数行の
# 文字列が閉じるまでを 1 つの値とみなす。閉じないまま終わるときや、括弧が余るときは -1。
function Get-TomlValueEnd {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text, [int]$Start = 0)
    # 1 行の文字列は、引用符が 3 つ並ぶ位置では一致させない。閉じていない """ を、空の文字列と
    # 別の文字列の並びと読み違えるため。複数行の文字列の閉じる側が 3〜5 個なのは、末尾の
    # 引用符 2 個までを中身に含められるため。
    $token = [regex]('\G(?:(?<skip>"""(?>(?:\\[\s\S]|(?!""")[^\\])*)"{3,5}|''''''[\s\S]*?''{3,5}' +
        '|(?!""")"(?>(?:\\[^\n]|[^"\\\n])*)"|(?!'''''')''[^''\n]*''|\#[^\n]*|[^"''\#\[\]{}\n]+)' +
        '|(?<open>[\[{])|(?<close>[\]}])|(?<eol>\n))')
    $depth = 0
    $pos = $Start
    while ($pos -lt $Text.Length) {
        $m = $token.Match($Text, $pos)
        if (-not $m.Success) { return -1 }   # 閉じない引用符
        if ($m.Groups['open'].Success) { $depth++ }
        if ($m.Groups['close'].Success) { $depth--; if ($depth -lt 0) { return -1 } }
        if ($m.Groups['eol'].Success -and $depth -eq 0) { return $pos }
        $pos += $m.Length
    }
    if ($depth -ne 0) { return -1 }
    return $pos
}

# TOML テキスト (改行は LF) のトップレベルのキーを走査する。読み取りと書き込みで「どこまでが
# 1 つの値か」の判断がずれないよう、両方がこれを使う。返すのは次の 3 つ。
#   Entries      : Key (そろえた表記) / Start (行頭) / ValueStart / End (値の最後の行の末尾)
#   SectionStart : 最初のセクションヘッダの行頭。無ければ -1
#   Broken       : 読めない箇所の説明。無ければ ''。見つけた時点で走査を止める (読めない行を
#                  飛ばすと、その行から始まる複数行の値の中をキーと取り違えるため)
function Get-TomlTopLevelLayout {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    $segment = '(?:"(?:\\.|[^"\\\n])*"|''[^''\n]*''|[A-Za-z0-9_-]+)'
    $keyPat = [regex]"\G[ \t]*(?<key>$segment(?:[ \t]*\.[ \t]*$segment)*)[ \t]*=[ \t]*"
    $sectionPat = [regex]'\G\s*\['
    $layout = @{ Entries = @(); SectionStart = -1; Broken = '' }
    $pos = 0
    while ($pos -lt $Text.Length) {
        $eol = $Text.IndexOf("`n", $pos)
        if ($eol -lt 0) { $eol = $Text.Length }
        $line = $Text.Substring($pos, $eol - $pos)
        if ($sectionPat.Match($line).Success) {
            $layout.SectionStart = $pos
            break
        }
        $m = $keyPat.Match($Text, $pos)
        if ($m.Success) {
            $key = ConvertTo-TomlCanonicalKey $m.Groups['key'].Value
            $valueStart = $pos + $m.Length
            $eol = Get-TomlValueEnd $Text $valueStart
            if ($eol -lt 0) { $layout.Broken = "$key の値が閉じていません"; break }
            $layout.Entries += @{ Key = $key; Start = $pos; ValueStart = $valueStart; End = $eol }
        } elseif ($line -notmatch '^\s*(#|$)') {
            $layout.Broken = "読めない行があります: $($line.Trim())"
            break
        }
        $pos = $eol + 1
    }
    return $layout
}

# TOML テキストの「トップレベル」キーを冪等に設定して返す (Linux booch_set_toml_key の
# Windows 版)。キーを最初のセクションヘッダ ([projects...] 等) より後に置くとその
# セクションのキーになってしまうため、置換・挿入ともに先頭〜最初のセクションの範囲に
# 限定する。$RawValue は TOML 表記そのまま (例: '"gpt-5.4"'。複数行も可)。CRLF は LF へ
# 正規化する (TOML として等価。混在改行を作らないため)。
# 既存の値が複数行なら、その全部の行を差し替える。キーは引用符の有無を無視し、大文字小文字は
# 区別して比べる (TOML のキーは区別するため。無視すると別キー 'Model' を書き換えてしまう)。
# $Content のトップレベル、$Key、$RawValue のどれかが TOML として読めなければ例外を投げる —
# どこまでが値か分からないまま書くと壊れた範囲を広げ、読めないキーは実行のたびに増えるため。
function Set-TomlTopLevelKey {
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Content,
        [Parameter(Mandatory)][string]$Key,
        [Parameter(Mandatory)][string]$RawValue
    )
    $canonical = ConvertTo-TomlCanonicalKey $Key
    if (-not $canonical) { throw "TOML のキーとして読めません: $Key" }
    $value = ($RawValue -replace "`r`n", "`n").TrimEnd("`n")
    # 値の後ろに別の行が続くものも受け付けない (2 回目の設定で、その行が重複する)。
    if ((Get-TomlValueEnd $value) -ne $value.Length) { throw "TOML の値として読めません: $Key = $RawValue" }
    $newLine = "$Key = $value"

    $body = ($Content -replace "`r`n", "`n").TrimEnd("`n")
    if ($body -eq '') { return "$newLine`n" }
    $layout = Get-TomlTopLevelLayout $body
    if ($layout.Broken) { throw "TOML として読めません。$($layout.Broken)" }

    foreach ($e in $layout.Entries) {
        if ($e.Key -ceq $canonical) {
            return $body.Substring(0, $e.Start) + $newLine + $body.Substring($e.End) + "`n"
        }
    }
    # 未存在: トップレベル末尾 (= 最初のセクションの直前、セクションが無ければ末尾) に挿入。
    if ($layout.SectionStart -ge 0) { return $body.Insert($layout.SectionStart, "$newLine`n") + "`n" }
    return "$body`n$newLine`n"
}

# TOML ファイルのトップレベル `key = value` だけを順序付きで読み取る。
# コメント行・空行を飛ばし、最初のセクションヘッダ (`[section]`) に達したら打ち切る。
# 値は TOML 表記のまま (複数行の値は改行も、行末のコメントも含めて) 保持するため、そのまま
# Set-TomlTopLevelKey / Update-CodexConfig の入力へ再利用できる。キーは、要らない引用符を
# 外して返す。閉じていない値や読めない行があれば警告し、その手前までを返す。
# 用途は dotfiles 側の codex/config.toml を SSOT として読むなど。
function Get-TomlTopLevelKeys {
    param([Parameter(Mandatory)][string]$Path)
    $keys = [ordered]@{}
    if (-not (Test-Path $Path)) { return $keys }

    $text = (Read-TextFile $Path) -replace "`r`n", "`n"
    $layout = Get-TomlTopLevelLayout $text
    foreach ($e in $layout.Entries) {
        $keys[$e.Key] = $text.Substring($e.ValueStart, $e.End - $e.ValueStart)
    }
    if ($layout.Broken) { Write-Warn "${Path}: $($layout.Broken) (ここから後ろは読みません)" }
    return $keys
}

# ~/.codex/config.toml をキー単位で冪等更新する (Linux booch_finalize_codex_config と
# 対称)。ユーザーが足した他キー・[projects] 等のセクションは壊さない。$Keys は
# [ordered]@{ キー = TOML 表記の値 } (選択は config の $CodexConfigKeys)。
# 既存のファイルか、渡されたキーと値が TOML として読めなければ、警告して何も書かない。
# config.toml がリンクを通って repo の中を指すときも、書かずに警告する。repo は $DotfilesDir で
# 渡す。省略するとエントリの $Script:DotfilesDir を使い、それも無ければ判定しない。
# 依存: Read-TextFile / Write-TextFile / Test-PathLinkedIntoRepo / Resolve-LinkedPath
# (lib/sync.ps1)。entry が全 lib をまとめて dot-source するため実行時は常に解決される。
function Update-CodexConfig {
    param(
        [Parameter(Mandatory)]$Keys,
        [string]$DotfilesDir = $Script:DotfilesDir
    )
    $configDir  = Join-Path $HOME '.codex'
    $configFile = Join-Path $configDir 'config.toml'
    # ディレクトリの作成も repo の中へ届くので、その前に判定する。
    if ($DotfilesDir -and (Test-PathLinkedIntoRepo $configFile $DotfilesDir)) {
        Write-Warn ('codex config.toml: {0} がリンクを通って repo の中 ({1}) を指すため、書き込みません' -f
            $configFile, (Resolve-LinkedPath $configFile))
        return
    }
    New-Item -ItemType Directory -Force -Path $configDir | Out-Null

    $content = if (Test-Path $configFile) { Read-TextFile $configFile } else { '' }
    $new = $content
    try {
        foreach ($k in $Keys.Keys) {
            $new = Set-TomlTopLevelKey -Content $new -Key $k -RawValue $Keys[$k]
        }
    } catch {
        Write-Warn "codex config.toml: 更新しません ($($_.Exception.Message))"
        return
    }
    if ($new -cne $content) {
        Write-TextFile $configFile $new
        Write-Ok "codex config.toml: キーを更新 ($($Keys.Keys -join ', '))"
    } else {
        Write-Ok 'codex config.toml: up to date'
    }
}
