#Requires -Version 5.1
#
# lib/system.ps1: 汎用機構 — タイムアウト/昇格/bin 配備/WSL・Tauri 掃除
#
# dotfiles-win.ps1 から dot-source される。
# $Script:DisableTimeout / $Script:SetupWinDir 等はエントリ側で定義される。
# 注意: $PSCommandPath に依存する Get-DotfilesDir / Restart-Elevated は
# 「本体スクリプト自身のパス」を要するためエントリに残している。

# --no-timeout 指定時は 0 (= 無制限) を返す。各 WebRequest の -TimeoutSec に渡す。
function Get-EffectiveTimeout {
    param([int]$Default)
    if ($Script:DisableTimeout) { return 0 }
    return $Default
}

# 現在のプロセスが管理者権限で動いているか。
function Test-IsElevated {
    $identity  = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltinRole]::Administrator)
}

# MSI を無人で削除し、msiexec の終了コードを返す (0 = 成功、3010 = 成功だが再起動が要る)。
# msiexec は System32 のフルパスで呼ぶ (管理者権限で動くので、PATH 上の同名の実行ファイルを拾わない)。
function Invoke-MsiUninstall {
    param([Parameter(Mandatory)][string]$ProductCode)
    $proc = Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\msiexec.exe') `
        -ArgumentList @('/x', $ProductCode, '/qn', '/norestart') `
        -Wait -PassThru
    return $proc.ExitCode
}

# ~/.local/bin へ配備する dotfiles-win 関連スクリプト。配備 (Update-DotfilesWinBin) と
# doctor の鮮度チェック (Show-DotfilesWinBinStatus) で共有する単一の SSOT。
$Script:DotfilesWinBinFiles = @('dotfiles-win', 'dotfiles-win.ps1', 'dotfiles-win.cmd')

# ~/.local/bin に dotfiles-win 関連スクリプト 3 本を実体コピーで配置する。
# シンボリックリンクではなく実体コピーなので、リポジトリ側を git pull で
# 更新しただけでは bin 配下が古いままになる。本関数を pull 直後にも呼んで
# 入れ替える必要がある。
# 配置先がリンクを通って repo の中を指すときは、marker も含めて書かずに警告する。
# 戻り値: $true なら 1 ファイル以上を更新／追加した
# 依存: Test-FilesEqual / Test-PathLinkedIntoRepo / Resolve-LinkedPath (lib/sync.ps1)。entry が
# 全 lib をまとめて dot-source するため実行時は常に解決される (単体読み込みする場合は sync.ps1 も
# 先に source すること)。
function Update-DotfilesWinBin {
    $binDir = Join-Path $HOME '.local\bin'
    $linkedMsg = '{0}: リンクを通って repo の中 ({1}) を指すため、書き込みません'
    # ディレクトリの作成も repo の中へ届くので、その前に判定する。
    if (Test-PathLinkedIntoRepo $binDir $Script:DotfilesDir) {
        Write-Warn ($linkedMsg -f $binDir, (Resolve-LinkedPath $binDir))
        return $false
    }
    New-Item -ItemType Directory -Force -Path $binDir | Out-Null
    $updated = $false
    foreach ($f in $Script:DotfilesWinBinFiles) {
        $src = Join-Path $Script:SetupWinDir $f
        $dst = Join-Path $binDir $f
        if (-not (Test-Path $src)) { continue }
        # 内容の比較より先に見る。配布元そのものを指すリンクは、内容が必ず一致する。
        if (Test-PathLinkedIntoRepo $dst $Script:DotfilesDir) {
            Write-Warn ($linkedMsg -f $dst, (Resolve-LinkedPath $dst))
            continue
        }
        if ((-not (Test-Path $dst)) -or (-not (Test-FilesEqual $src $dst))) {
            Copy-Item $src $dst -Force
            Write-Ok "${f}: deployed to $binDir"
            $updated = $true
        } else {
            Write-Ok "${f}: up to date in $binDir"
        }
    }
    # 配備コピー (~/.local/bin) は自身のパスから repo を辿れないため、repo root を
    # marker に記録しておく。Get-DotfilesDir がここから lib/config の参照先を解決する
    # （clone 先が ~/dotfiles 以外でも、一度 repo 本体を実行すれば以降は追従する）。
    $marker = Join-Path $binDir 'dotfiles-win.root'
    if (Test-PathLinkedIntoRepo $marker $Script:DotfilesDir) {
        Write-Warn ($linkedMsg -f $marker, (Resolve-LinkedPath $marker))
    } else {
        Set-Content -Path $marker -Value $Script:DotfilesDir -Encoding UTF8
    }
    return $updated
}

# ~/.local/bin の配備コピーが repo (setup-win/) と一致しているかを doctor 向けに表示する
# (Linux の symlink 配置診断 booch_doctor_symlinks に相当)。実体コピー方式は git pull 後に
# bin 配下だけ古くなる構造があるため、STALE を可視化する。情報表示のみで missing 集計には
# 影響しない (sync / setup を回せば Update-DotfilesWinBin が入れ替える)。
# リンクを通って repo の中を指す配置先は LINKED と表示する。Update-DotfilesWinBin が書かない
# 状態なので、sync / setup では直らない。
function Show-DotfilesWinBinStatus {
    param([int]$LabelWidth = 28)
    $binDir = Join-Path $HOME '.local\bin'
    foreach ($f in $Script:DotfilesWinBinFiles) {
        $src   = Join-Path $Script:SetupWinDir $f
        $dst   = Join-Path $binDir $f
        $label = "bin/$f"
        if (-not (Test-Path $src)) {
            Write-Status $label 'REPO MISSING' Red '' $LabelWidth
        } elseif (Test-PathLinkedIntoRepo $dst $Script:DotfilesDir) {
            # 内容の比較より先に見る。配布元そのものを指すリンクは必ず一致し、OK と出てしまう。
            Write-Status $label 'LINKED' Yellow "points into repo: $(Resolve-LinkedPath $dst)" $LabelWidth
        } elseif (-not (Test-Path $dst)) {
            Write-Status $label 'NOT DEPLOYED' Yellow 'run dotfiles-win sync' $LabelWidth
        } elseif (Test-FilesEqual $src $dst) {
            Write-Status $label 'OK' Green '' $LabelWidth
        } else {
            Write-Status $label 'STALE' Yellow 'run dotfiles-win sync' $LabelWidth
        }
    }
}

# Git for Windows のインストールディレクトリ配下から起動しているプロセスを列挙する。
# Git.Git の winget upgrade (Inno Setup) は bash.exe 等が実行中だと、サイレント実行
# (/VERYSILENT /SUPPRESSMSGBOXES) の Retry/Cancel が自動 Cancel されて abort する。
# FromBash ガードは自プロセス由来の bash しか防げないため、別ウィンドウの git bash
# (Claude Code のセッション等) を upgrade 前にこれで検出してスキップ判断に使う。
function Get-GitForWindowsProcess {
    # git.exe の場所から install root を辿る (<root>\cmd\git.exe 等)。無ければ既定パス。
    $gitRoot = $null
    $gitCmd = Get-Command git.exe -ErrorAction SilentlyContinue
    if ($gitCmd -and $gitCmd.Source) {
        $dir = Split-Path -Parent $gitCmd.Source
        while ($dir -and ((Split-Path -Leaf $dir) -match '^(cmd|bin|core|mingw64|usr)$')) {
            $dir = Split-Path -Parent $dir
        }
        $gitRoot = $dir
    }
    if (-not $gitRoot) { $gitRoot = 'C:\Program Files\Git' }
    if (-not (Test-Path $gitRoot)) { return @() }

    # 実行ファイルパスが install root 配下のプロセスを列挙する (WSL の
    # C:\Windows\System32\bash.exe 等は除外される)。アクセスできないプロセスの
    # Path は $null になるだけなので追加のエラー処理は不要。
    $prefix = $gitRoot.TrimEnd('\') + '\'
    return @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
        $_.Path -and $_.Path.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)
    })
}

# 現在のプロセスの祖先を近い順に列挙する (自プロセスは含まない)。各要素は ProcessId と Name を持つ。
# 親が既に終了していれば、その要素の Name は空で、そこより上はたどれない。
# プロセス一覧は 1 回だけ取り、メモリ上で親をたどる (1 階層ごとに CIM を引くと、深いと数秒かかる)。
function Get-CurrentProcessAncestor {
    $procs = @{}
    Get-CimInstance Win32_Process -Property ProcessId, ParentProcessId, Name -ErrorAction SilentlyContinue |
        ForEach-Object { $procs[[int]$_.ProcessId] = $_ }
    $result = @()
    $id = $PID
    # 親を順にたどる。PID 再利用で系譜が循環する可能性に備えて上限を置く。
    for ($i = 0; $i -lt 32; $i++) {
        $p = $procs[$id]
        if (-not $p -or -not $p.ParentProcessId) { break }
        $id = [int]$p.ParentProcessId
        $parent = $procs[$id]
        $name = if ($parent) { [string]$parent.Name } else { '' }
        $result += [pscustomobject]@{ ProcessId = $id; Name = $name }
    }
    return $result
}

# 現在のプロセスの祖先 PID を列挙する (自プロセスは含まない)。
# Git for Windows 更新前の bash 終了で「自分の祖先を殺して自爆」しないための
# 判定に使う (FromBash ラッパーを介さず git bash 内で powershell を開いた
# ケースは環境変数では検出できないため、プロセス系譜で見る)。
function Get-CurrentProcessAncestorId {
    return @(Get-CurrentProcessAncestor | ForEach-Object { $_.ProcessId })
}

# ファイルが実際にディスク上で占有しているバイト数を返す (論理サイズではない)。
# WSL の ext4.vhdx は sparse ファイルなので、Length (論理サイズ) は実消費を大きく上回る
# (実測: 論理 213GB に対し実占有 151GB)。空き容量の話をするときに見るべきは後者なので、
# GetCompressedFileSize で割当済みバイト数を取る。取得できなければ Length を返す。
function Get-FileAllocatedSize {
    param([Parameter(Mandatory)][string]$Path)
    if (-not ('BoochWinFileSize' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public class BoochWinFileSize {
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    public static extern uint GetCompressedFileSizeW(string lpFileName, out uint lpFileSizeHigh);
}
'@
    }
    try {
        $high = 0
        $low = [BoochWinFileSize]::GetCompressedFileSizeW($Path, [ref]$high)
        # 失敗時は 0xFFFFFFFF が返る (下位のみで判定できないので high と併せて見る)。
        if ($low -eq [uint32]::MaxValue -and $high -eq 0) { return (Get-Item -LiteralPath $Path).Length }
        return (([long]$high -shl 32) -bor [long]$low)
    } catch {
        return (Get-Item -LiteralPath $Path).Length
    }
}

# ファイルが NTFS の sparse ファイルか。WSL の vhdx では重要な分岐点になる:
#   sparse   → ゲストの TRIM (fstrim) で実占有が自動的に減る。一方 VHD API の制限で
#              compact (Optimize-VHD / diskpart) は**使えない**
#              ("Virtual hard disk files ... must not be sparse")
#   非 sparse → 一度膨らんだら自動では減らない。減らすには compact が要る
function Test-FileSparse {
    param([Parameter(Mandatory)][string]$Path)
    return ((Get-Item -LiteralPath $Path).Attributes -band [System.IO.FileAttributes]::SparseFile) -ne 0
}

# 登録済み WSL ディストリビューションの ext4.vhdx パスを列挙する。
function Get-WslVhdxPath {
    $lxssRoot = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss'
    $result = @()
    if (-not (Test-Path $lxssRoot)) { return $result }
    foreach ($key in Get-ChildItem $lxssRoot -ErrorAction SilentlyContinue) {
        $props = Get-ItemProperty $key.PSPath -ErrorAction SilentlyContinue
        if ($props -and $props.BasePath) {
            $base = $props.BasePath -replace '^\\\\\?\\', ''
            $vhdx = Join-Path $base 'ext4.vhdx'
            if (Test-Path $vhdx) {
                $result += [pscustomobject]@{
                    Name = $props.DistributionName
                    Vhdx = $vhdx
                }
            }
        }
    }
    return $result
}

# Tauri/Rust プロジェクトの src-tauri/target (Rust ビルド成果物、数 GB に
# なりがち) を掃除する。Windows ユーザーディレクトリ (C:\Users\<user>) 直下の
# 各フォルダ配下を探索する。AppData 等の隠し/システムフォルダは -Force を
# 付けないことで除外される。誤削除を避けるため src-tauri マーカーを持つ
# ディレクトリに限定し、cargo があれば cargo clean、無ければディレクトリ削除で
# フォールバックする。
function Clear-TauriTargets {
    if (-not (Test-Path $HOME)) {
        Write-Warn "ユーザーディレクトリが見つかりません: $HOME"
        return
    }

    $found = 0
    $freed = 0
    # $HOME 直下フォルダ配下を深さ 4 まで探索 (隠しフォルダは -Force 無しで除外)
    $tauriDirs = Get-ChildItem -Path $HOME -Directory -Recurse -Depth 4 -Filter 'src-tauri' -ErrorAction SilentlyContinue
    foreach ($d in $tauriDirs) {
        $target = Join-Path $d.FullName 'target'
        if (-not (Test-Path $target)) { continue }

        $sz = (Get-ChildItem -Path $target -Recurse -Force -File -ErrorAction SilentlyContinue |
            Measure-Object -Property Length -Sum).Sum
        if (-not $sz) { $sz = 0 }
        $proj = Split-Path -Parent $d.FullName
        Write-Info ('cleaning {0} ({1:N0} MB)...' -f $proj, ($sz / 1MB))

        $manifest = Join-Path $d.FullName 'Cargo.toml'
        $ok = $false
        if ((Test-Cmd 'cargo') -and (Test-Path $manifest)) {
            Invoke-Quiet { & cargo clean --manifest-path $manifest 2>&1 | Out-Null }
            $ok = (-not (Test-Path $target))
        }
        if (-not $ok) {
            try { Remove-Item $target -Recurse -Force -ErrorAction Stop; $ok = $true } catch {}
        }
        if ($ok) {
            Write-Ok ('{0}: {1:N0} MB 解放' -f (Split-Path -Leaf $proj), ($sz / 1MB))
            $found++
            $freed += $sz
        } else {
            Write-Fail ('{0}: target 削除失敗' -f (Split-Path -Leaf $proj))
        }
    }

    if ($found -eq 0) {
        Write-Ok 'クリア対象の Tauri target はありませんでした'
    } else {
        Write-Ok ('Tauri target を {0} 件クリア (~{1:N0} MB 解放)' -f $found, ($freed / 1MB))
    }
}
