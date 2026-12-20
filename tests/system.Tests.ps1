#requires -Version 5.1
# lib/system.ps1 のプロセス系譜の列挙を検証する (Pester 5)。Get-CimInstance をモックし、
# プロセス一覧を 1 回だけ取ってメモリ上で親をたどることを確認する。

BeforeAll {
    $script:Root = Split-Path $PSScriptRoot -Parent
    $lib = Join-Path $script:Root 'lib'
    . (Join-Path $lib 'common.ps1')
    . (Join-Path $lib 'system.ps1')

    function New-TestProcess {
        param([int]$Id, [int]$Parent, [string]$Name)
        [pscustomobject]@{ ProcessId = $Id; ParentProcessId = $Parent; Name = $Name }
    }
}

Describe 'Get-CurrentProcessAncestor' {
    It '近い順に祖先をたどり、プロセス一覧は 1 回だけ取る' {
        Mock Get-CimInstance {
            New-TestProcess $PID 200 'pwsh.exe'
            New-TestProcess 200 300 'bash.exe'
            New-TestProcess 300 0 'wsl.exe'
            New-TestProcess 999 1 'other.exe'
        }
        $a = Get-CurrentProcessAncestor
        $a.ProcessId | Should -Be @(200, 300)
        $a.Name | Should -Be @('bash.exe', 'wsl.exe')
        Should -Invoke Get-CimInstance -Times 1 -Exactly
    }

    It '終了済みの親は名前を空にして、そこで止まる' {
        Mock Get-CimInstance { New-TestProcess $PID 200 'pwsh.exe' }
        $a = @(Get-CurrentProcessAncestor)
        $a.Count | Should -Be 1
        $a[0].ProcessId | Should -Be 200
        $a[0].Name | Should -Be ''
    }

    It '系譜が循環しても上限で止まる' {
        Mock Get-CimInstance {
            New-TestProcess $PID 200 'pwsh.exe'
            New-TestProcess 200 300 'a.exe'
            New-TestProcess 300 200 'b.exe'
        }
        @(Get-CurrentProcessAncestor).Count | Should -Be 32
    }
}

Describe 'Get-CurrentProcessAncestorId' {
    It '祖先の PID を近い順に返す' {
        Mock Get-CurrentProcessAncestor { @([pscustomobject]@{ ProcessId = 200; Name = 'a' }, [pscustomobject]@{ ProcessId = 300; Name = '' }) }
        Get-CurrentProcessAncestorId | Should -Be @(200, 300)
    }
}

# $HOME を一時ディレクトリへ向けて、実際の junction で確かめる。ファイルの symlink は作成に
# 権限が要るので、Get-Item の戻り値だけを差し替える。
Describe 'Update-DotfilesWinBin / Show-DotfilesWinBinStatus' {
    BeforeAll { . (Join-Path $script:Root 'lib\sync.ps1') }
    BeforeEach {
        $script:Base = Join-Path $TestDrive ('h_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        $script:DotfilesDir = Join-Path $script:Base 'repo'
        $script:SetupWinDir = Join-Path $script:DotfilesDir 'setup-win'
        $script:Bin = Join-Path $script:Base 'home\.local\bin'
        New-Item -ItemType Directory -Force $script:SetupWinDir, "$script:DotfilesDir\other", "$script:Base\home\.local" | Out-Null
        foreach ($f in $Script:DotfilesWinBinFiles) { Write-TextFile "$script:SetupWinDir\$f" "NEW $f" }
        $script:PrevHome = $HOME
        Set-Variable HOME "$script:Base\home" -Force
        $HOME | Should -Be "$script:Base\home"   # 差し替わらなければ、実環境へ書く前に止める
        Mock Write-Ok {}; Mock Write-Warn {}; Mock Write-Status {}
    }
    AfterEach {
        Set-Variable HOME $script:PrevHome -Force
        $link = Get-Item $script:Bin -Force -ErrorAction SilentlyContinue
        if ($link.LinkType) { $link.Delete() }
    }

    It 'リンクが無ければ配備して marker を書き、2 回目は更新しない' {
        Update-DotfilesWinBin | Should -BeTrue
        Read-TextFile "$script:Bin\dotfiles-win.ps1" | Should -BeExactly 'NEW dotfiles-win.ps1'
        (Get-Content "$script:Bin\dotfiles-win.root" -Encoding UTF8) | Should -Be $script:DotfilesDir
        Update-DotfilesWinBin | Should -BeFalse
        Show-DotfilesWinBinStatus
        Should -Invoke Write-Status -Times 3 -Exactly -ParameterFilter { $Status -eq 'OK' }
        Should -Invoke Write-Warn -Times 0 -Exactly
    }

    It '~/.local/bin が repo の <To> を指すとき、marker も含めて何も書かず、LINKED と表示する' -ForEach @(
        @{ To = 'other' }, @{ To = 'setup-win' }
    ) {
        New-Item -ItemType Junction -Path $script:Bin -Value "$script:DotfilesDir\$To" | Out-Null
        $before = @(Get-ChildItem $script:DotfilesDir -Recurse -File | ForEach-Object FullName)
        Update-DotfilesWinBin | Should -BeFalse
        @(Get-ChildItem $script:DotfilesDir -Recurse -File | ForEach-Object FullName) | Should -Be $before
        Should -Invoke Write-Warn -Times 1 -Exactly
        Show-DotfilesWinBinStatus
        Should -Invoke Write-Status -Times 3 -Exactly -ParameterFilter { $Status -eq 'LINKED' }
    }

    It '~/.local が repo の中を指すとき、repo の中に bin を作らない' {
        Remove-Item "$script:Base\home\.local"
        New-Item -ItemType Junction -Path "$script:Base\home\.local" -Value "$script:DotfilesDir\other" | Out-Null
        try {
            Update-DotfilesWinBin | Should -BeFalse
            Test-Path "$script:DotfilesDir\other\bin" | Should -BeFalse
        } finally { (Get-Item "$script:Base\home\.local" -Force).Delete() }
    }

    It 'ファイル <File> だけがリンクなら、それだけを書かずに残す' -ForEach @(
        @{ File = 'dotfiles-win.ps1'; Linked = 1 }, @{ File = 'dotfiles-win.root'; Linked = 0 }
    ) {
        New-Item -ItemType Directory $script:Bin | Out-Null
        Write-TextFile "$script:Bin\$File" 'OLD'
        $script:LinkFile = "$script:Bin\$File"
        # -ParameterFilter で絞らないのは、一致しない呼び出しを Pester 6 が本物へ渡さず例外にするため。
        # 本物を変数から呼ぶのは、名前で呼ぶと Pester 5 ではモックへ戻って再帰するため。
        $script:RealGetItem = Get-Command Get-Item -CommandType Cmdlet
        Mock Get-Item {
            if ("$LiteralPath" -eq $script:LinkFile) {
                [pscustomobject]@{ LinkType = 'SymbolicLink'; Target = "$script:DotfilesDir\other\f" }
            } elseif ($LiteralPath) {
                & $script:RealGetItem -LiteralPath $LiteralPath -Force -ErrorAction SilentlyContinue
            } else {
                & $script:RealGetItem -Path $Path -Force -ErrorAction SilentlyContinue
            }
        }
        Update-DotfilesWinBin | Should -BeTrue
        Read-TextFile $script:LinkFile | Should -BeExactly 'OLD'
        Read-TextFile "$script:Bin\dotfiles-win.cmd" | Should -BeExactly 'NEW dotfiles-win.cmd'
        Test-Path "$script:Bin\dotfiles-win.root" | Should -BeTrue
        Should -Invoke Write-Warn -Times 1 -Exactly
        Show-DotfilesWinBinStatus
        Should -Invoke Write-Status -Times $Linked -Exactly -ParameterFilter { $Status -eq 'LINKED' }
    }
}
