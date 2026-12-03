#Requires -Version 5.1
#
# lib/python.ps1: 汎用機構 — Python Install Manager (pymanager) による Python 本体の導入と更新、
# 従来のインストーラーで入れた Python の撤去
#
# dotfiles-win.ps1 から dot-source される。どの版を入れるか (例: '3.15') は個人選択なので
# 利用側の config に置く。Install Manager 自体は winget (Python.PythonInstallManager) で入れる。
#
# 従来のインストーラー (burn の exe。winget の Python.Python.3.X) は 3.14 から非推奨で、3.16 以降は
# 作られない (PEP 773)。3.13 の Windows 用インストーラーは 3.13.17 で終わり、winget の
# Python.Python.3.13 もそれ以上は更新されない。そこで本体は Install Manager で入れ、版は X.Y で
# 固定してパッチ版だけを pymanager install --update で追う。次の X.Y へは利用側が config で上げる。
#
# 従来のインストーラーで入れた Python が残っていれば、Install Manager の版が入った後にだけ撤去する
# (Install-Python -RemoveLegacy)。**系列 (X.Y) を問わず、従来のインストーラーで入れたものはすべて撤去する**
# (Install Manager へ移したら従来の版は持たない、という選択。別の系列を従来のまま残したいなら
# -RemoveLegacy を付けない)。撤去するのは次の 3 つ。
# - bundle (HKCU / HKLM の「Python 3.X.Y (64-bit)」の登録)。bundle の exe に /uninstall /quiet を渡す。
#   winget uninstall を使わないのは、winget が Install Manager の登録 (Python 3.15.2) も
#   Python.Python.3.13 に対応付けるため (ID では取り違える)
# - bundle を消しても残る空のインストール先 (Python313\Lib\site-packages など) と、それを指す
#   PATH (Python313 / Python313\Scripts。全ユーザー向けならシステムの PATH)。ファイルが残っていれば消さない
# - legacy launcher (MSI の「Python Launcher」。C:\Windows\py.exe)。bundle を消しても残り、
#   py install などのサブコマンドを持たないので Install Manager の py を隠す。全ユーザー向け
#   (HKLM) の削除は管理者権限が要るので、権限が無い回は警告だけ出す (lib/go.ps1 の MSI 版と同じ形)
#
# pymanager は初回の構成確認などで [y/N] を尋ねる。setup を止めないよう、標準入力に 'n' を流して
# すべて断る (PATH への global shortcuts の追加も断る。py / python は WindowsApps の
# エイリアスで足りる)。
# 依存: Test-Cmd / Invoke-Quiet / Write-* (lib/common.ps1)、Test-IsElevated / Invoke-MsiUninstall (lib/system.ps1)、
# Remove-PathEntry / Update-SessionPath (lib/winget.ps1)。entry が全 lib をまとめて dot-source する。
#
# テスト用の継ぎ目 (seam):
#   Invoke-PythonManager           pymanager の実行 (副作用)。終了コードを返す
#   Get-PythonManagerJson          pymanager list -f json の出力 (versions の配列)
#   Get-PythonUninstallEntry       アンインストール情報のレジストリ (HKCU / HKLM)
#   Get-PythonPep514InstallPath    PEP 514 の登録にある InstallPath
#   Invoke-PythonBundleUninstall   bundle の exe の /uninstall /quiet (副作用)。終了コードを返す
#   Invoke-MsiUninstall            msiexec /x の実行 (副作用。lib/system.ps1)。終了コードを返す

# pymanager の質問への答え (標準入力へ流す)。すべて断る。
$Script:PythonManagerAnswers = @('n', 'n', 'n', 'n', 'n', 'n', 'n', 'n')

# pymanager を実行して終了コードを返す。尋ねられたら断るよう、標準入力に 'n' を流す。
function Invoke-PythonManager {
    param([Parameter(Mandatory)][string[]]$Arguments)
    $pmArgs = $Arguments
    Invoke-Quiet { $Script:PythonManagerAnswers | & pymanager @pmArgs } | Out-Host
    return $LASTEXITCODE
}

# pymanager list -f json <引数> の versions を返す。pymanager が無いか、出力を読めなければ $null。
function Get-PythonManagerJson {
    param([string[]]$Arguments = @())
    if (-not (Test-Cmd 'pymanager')) { return $null }
    $listArgs = $Arguments
    try {
        # 出力を受けるので質問は画面に出ない。初回の構成確認で止まらないよう、ここでも 'n' を流す。
        $raw = Invoke-Quiet { $Script:PythonManagerAnswers | & pymanager list -f json @listArgs 2>$null | Out-String }
        if ($LASTEXITCODE -ne 0) { return $null }
        return , @((ConvertFrom-Json -InputObject $raw -ErrorAction Stop).versions)
    } catch {
        return $null
    }
}

# 'X.Y.Z' を [version] にする。'3.15.0a1' のような比較できない表記は $null。
function ConvertTo-PythonVersion {
    param([string]$Version)
    if ($Version -match '^\d+\.\d+(\.\d+)?$') { return [version]$Version }
    return $null
}

# versions の配列から $Version (X.Y) の系列で版が最大のものを返す (無ければ $null)。tag が 'X.Y' か
# 'X.Y-64' のもの (既定のプラットフォーム) だけを見る。同じ系列の 32-bit / arm64 / free-threaded ('X.Yt') は選ばない。
function Select-PythonRuntime {
    param([object[]]$Runtimes, [Parameter(Mandatory)][string]$Version)
    $best = $null
    $bestVer = $null
    foreach ($r in @($Runtimes)) {
        if (-not $r) { continue }
        if (@($Version, "$Version-64") -notcontains [string]$r.tag) { continue }
        $sv = [string]$r.'sort-version'
        if (-not $sv.StartsWith("$Version.")) { continue }
        $v = ConvertTo-PythonVersion $sv
        if (-not $v) { continue }
        if (-not $bestVer -or $v -gt $bestVer) {
            $best = $r
            $bestVer = $v
        }
    }
    return $best
}

# Install Manager で入れた $Version (X.Y) の Python を返す (未導入なら $null)。'sort-version' ('X.Y.Z') と
# prefix (インストール先) を持つ。
function Get-PythonManagedRuntime {
    param([Parameter(Mandatory)][string]$Version)
    return (Select-PythonRuntime -Runtimes (Get-PythonManagerJson -Arguments @('--only-managed', $Version)) -Version $Version)
}

# アンインストール情報の登録を返す。Scope ('User' / 'Machine') を足した Get-ItemProperty の結果の配列。
# Get-PythonLegacyBundle / Get-PythonLegacyLauncher に -Entries で渡せば、走査を 1 回で済ませられる。
function Get-PythonUninstallEntry {
    $keys = @(
        @{ Path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*';             Scope = 'User' }
        @{ Path = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*';             Scope = 'Machine' }
        @{ Path = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'; Scope = 'Machine' }
    )
    $found = @()
    foreach ($k in $keys) {
        $items = Get-ItemProperty -Path $k.Path -ErrorAction SilentlyContinue |
            Where-Object { [string]$_.DisplayName -like 'Python*' }
        foreach ($i in @($items)) {
            $i | Add-Member -NotePropertyName Scope -NotePropertyValue $k.Scope -Force
            $found += $i
        }
    }
    return $found
}

# 従来のインストーラーで入れた Python の bundle を返す。返すのは DisplayName / Version ('X.Y.Z') /
# Tag (PEP 514 の 'X.Y' / 'X.Y-32' / 'X.Y-arm64') / Scope / BundleCachePath を持つ項目の配列 (無ければ空)。
# Install Manager の登録 (「Python 3.15.2」。括弧の付かない表示名) は含めない。$Entries を省くと走査する。
function Get-PythonLegacyBundle {
    param([object[]]$Entries = @(Get-PythonUninstallEntry))
    $found = @()
    foreach ($e in @($Entries)) {
        $name = [string]$e.DisplayName
        if ($name -notmatch '^Python (\d+)\.(\d+)\.(\d+)\S* \((64-bit|32-bit|ARM64)\)$') { continue }
        if (-not $e.BundleCachePath) { continue }
        $suffix = switch ($Matches[4]) { '32-bit' { '-32' } 'ARM64' { '-arm64' } default { '' } }
        $found += [pscustomobject]@{
            DisplayName     = $name
            Version         = "$($Matches[1]).$($Matches[2]).$($Matches[3])"
            Tag             = "$($Matches[1]).$($Matches[2])$suffix"
            Scope           = [string]$e.Scope
            BundleCachePath = [string]$e.BundleCachePath
        }
    }
    return $found
}

# 従来のインストーラーの Python Launcher (MSI) を返す。ProductCode / Version / Scope を持つ項目の配列。
# $Entries を省くと走査する。
function Get-PythonLegacyLauncher {
    param([object[]]$Entries = @(Get-PythonUninstallEntry))
    $found = @()
    foreach ($e in @($Entries)) {
        if ([string]$e.DisplayName -ne 'Python Launcher') { continue }
        if ([string]$e.PSChildName -notmatch '^\{[0-9A-Fa-f\-]+\}$') { continue }
        $found += [pscustomobject]@{
            ProductCode = [string]$e.PSChildName
            Version     = [string]$e.DisplayVersion
            Scope       = [string]$e.Scope
        }
    }
    return $found
}

# PEP 514 の登録 (Software\Python\PythonCore\<Tag>\InstallPath) にあるインストール先を返す (無ければ '')。
function Get-PythonPep514InstallPath {
    param(
        [Parameter(Mandatory)][string]$Tag,
        [Parameter(Mandatory)][string]$Scope
    )
    $roots = if ($Scope -eq 'User') {
        @('HKCU:\Software\Python\PythonCore')
    } else {
        @('HKLM:\SOFTWARE\Python\PythonCore', 'HKLM:\SOFTWARE\WOW6432Node\Python\PythonCore')
    }
    foreach ($root in $roots) {
        $key = Join-Path (Join-Path $root $Tag) 'InstallPath'
        $value = (Get-ItemProperty -LiteralPath $key -ErrorAction SilentlyContinue).'(default)'
        if ($value) { return ([string]$value).TrimEnd('\') }
    }
    return ''
}

# bundle の exe に /uninstall /quiet を渡して実行し、終了コードを返す (0 / 3010 = 成功)。
function Invoke-PythonBundleUninstall {
    param([Parameter(Mandatory)][string]$BundleCachePath)
    $proc = Start-Process -FilePath $BundleCachePath -ArgumentList @('/uninstall', '/quiet', '/norestart') `
        -Wait -PassThru
    return $proc.ExitCode
}

# bundle を消した後に残るインストール先 $Dir を片付ける。ファイルが 1 つも無ければフォルダを消し、
# PATH から $Dir と $Dir\Scripts を取り除く ($Scope が 'Machine' ならシステムの PATH から。呼び出し側は
# 管理者権限があるときだけ Machine を渡す)。ファイルが残っていれば (利用者が入れたものかもしれないので)
# どちらも残して警告する。
function Clear-PythonLegacyDir {
    param(
        [Parameter(Mandatory)][string]$Dir,
        [ValidateSet('User', 'Machine')][string]$Scope = 'User'
    )
    if (Test-Path -LiteralPath $Dir) {
        $file = Get-ChildItem -LiteralPath $Dir -Recurse -File -Force -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if ($file) {
            Write-Warn "Python: $Dir にファイルが残っているので、フォルダと PATH の登録を残します"
            return
        }
        Remove-Item -LiteralPath $Dir -Recurse -Force -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $Dir) {
            Write-Warn "Python: 空の $Dir を削除できませんでした"
            return
        }
    }
    $removed = @()
    foreach ($p in @($Dir, (Join-Path $Dir 'Scripts'))) {
        if (Remove-PathEntry -Path $p -Scope $Scope) { $removed += $p }
    }
    $which = if ($Scope -eq 'Machine') { 'システム' } else { 'ユーザー' }
    if ($removed.Count -gt 0) { Write-Ok "Python: ${which}の PATH から $($removed -join ', ') を外しました" }
}

# 従来のインストーラーで入れた Python (bundle と legacy launcher) を撤去する。$KeepDir (Install Manager の
# インストール先) と同じ場所は片付けない。bundle が 1 つでも残ったら launcher は消さない
# (bundle の構成要素なので、先に消すと bundle の登録と食い違う)。
function Remove-PythonLegacyInstall {
    param([string[]]$KeepDir = @())
    $elevated = Test-IsElevated
    $keep = @($KeepDir | Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\') })
    $entries = @(Get-PythonUninstallEntry)
    $bundles = @(Get-PythonLegacyBundle -Entries $entries)
    $removedAny = $false
    foreach ($b in $bundles) {
        if ($b.Scope -eq 'Machine' -and -not $elevated) {
            Write-Warn "Python: 従来のインストーラーの $($b.DisplayName) (全ユーザー向け) が残っています。管理者で再実行すると削除します"
            continue
        }
        if (-not (Test-Path -LiteralPath $b.BundleCachePath)) {
            # setup では直せないので Fail にしない (毎回の FAIL が本当の失敗を埋もれさせる)。
            $minor = ($b.Tag -split '-')[0]
            Write-Warn ("Python: $($b.DisplayName) は bundle の exe が無いため削除できません ($($b.BundleCachePath))。" +
                "winget install --id Python.Python.$minor -e --force で登録を直してから再実行するか、手で削除してください")
            continue
        }
        $dir = Get-PythonPep514InstallPath -Tag $b.Tag -Scope $b.Scope
        Write-Info "Python: 従来のインストーラーの $($b.DisplayName) を削除します..."
        $code = Invoke-PythonBundleUninstall -BundleCachePath $b.BundleCachePath
        if ($code -ne 0 -and $code -ne 3010) {
            Write-Fail "Python: $($b.DisplayName) の削除に失敗 (exit $code)"
            continue
        }
        Write-Ok "Python: $($b.DisplayName) を削除しました"
        $removedAny = $true
        if ($dir -and ($keep -notcontains $dir)) { Clear-PythonLegacyDir -Dir $dir -Scope $b.Scope }
    }

    # bundle を消した回は登録が変わったので読み直す (残った bundle と launcher を正しく見るため)。
    if ($removedAny) { $entries = @(Get-PythonUninstallEntry) }
    $launchers = if (@(Get-PythonLegacyBundle -Entries $entries).Count -eq 0) { @(Get-PythonLegacyLauncher -Entries $entries) } else { @() }
    foreach ($l in $launchers) {
        if ($l.Scope -eq 'Machine' -and -not $elevated) {
            Write-Warn "Python: 従来のインストーラーの Python Launcher ($($l.Version)) が残っています。Install Manager の py を隠すので、管理者で再実行すると削除します"
            continue
        }
        $code = Invoke-MsiUninstall -ProductCode $l.ProductCode
        if ($code -ne 0 -and $code -ne 3010) {
            Write-Fail "Python: Python Launcher ($($l.Version)) の削除に失敗 (msiexec exit $code)"
        } else {
            Write-Ok "Python: Python Launcher ($($l.Version)) を削除しました"
        }
    }
    Update-SessionPath
}

# Python 本体 ($Version は 'X.Y') を Install Manager で導入し、導入済みならパッチ版を更新する。
# 結果は表示し、例外は投げない (利用側の setup を止めない)。
# -RemoveLegacy を付けると、$Version が Install Manager で入っていることを確かめた後にだけ、従来の
# インストーラーで入れた Python を撤去する (Remove-PythonLegacyInstall)。導入や更新に失敗した回は撤去しない。
function Install-Python {
    param(
        [Parameter(Mandatory)][string]$Version,
        [switch]$RemoveLegacy
    )
    if ($Version -notmatch '^\d+\.\d+$') {
        Write-Fail "Python: 版は 'X.Y' の形で指定してください ($Version)"
        return
    }
    if (-not (Test-Cmd 'pymanager')) {
        Write-Fail 'Python: pymanager が見つかりません (winget の Python.PythonInstallManager で入れてください)'
        return
    }

    $before = [string](Get-PythonManagedRuntime -Version $Version).'sort-version'
    if ($before) {
        $pmArgs = @('install', '--update', $Version)
    } else {
        $pmArgs = @('install', $Version)
        Write-Info "Python: $Version を Install Manager で導入します..."
    }
    $code = Invoke-PythonManager -Arguments $pmArgs
    $runtime = Get-PythonManagedRuntime -Version $Version
    $after = [string]$runtime.'sort-version'
    if ($code -ne 0 -or -not $after) {
        Write-Fail "Python: $Version の導入 / 更新に失敗 (pymanager exit $code)"
        return
    }
    if (-not $before) {
        Write-Ok "Python: $after"
    } elseif ($before -ne $after) {
        Write-Ok "Python: $before → $after"
    } else {
        Write-Ok "Python: $after (up to date)"
    }

    if ($RemoveLegacy) {
        Remove-PythonLegacyInstall -KeepDir @([string]$runtime.prefix)
    }
}
