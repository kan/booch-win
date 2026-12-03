#requires -Version 5.1
# lib/python.ps1 の Python 本体の導入と、従来のインストーラーで入れた Python の撤去を検証する (Pester 5)。
# pymanager、レジストリ、bundle の exe、msiexec は seam をモックし、実際のインストーラーは使わない。
# 空のインストール先の片付けは TestDrive の実フォルダで確かめる。
#
# 見たいのは次の 4 点。
# - 未導入なら install、導入済みなら install --update を呼ぶこと。失敗した回は撤去しないこと
# - 従来の bundle と Install Manager の登録を取り違えないこと
# - 全ユーザー向けの撤去は管理者権限があるときだけ行い、bundle が残る間は launcher を消さないこと
# - 撤去後のインストール先は、ファイルが残っていればフォルダも PATH も残すこと

BeforeAll {
    $script:Root = Split-Path $PSScriptRoot -Parent
    $lib = Join-Path $script:Root 'lib'
    . (Join-Path $lib 'common.ps1')
    . (Join-Path $lib 'system.ps1')
    . (Join-Path $lib 'winget.ps1')
    . (Join-Path $lib 'python.ps1')

    function New-TestRuntime {
        param([string]$Version, [string]$Prefix = 'C:\py\pythoncore', [string]$Tag = '')
        if (-not $Tag) { $Tag = (($Version -split '\.')[0..1] -join '.') + '-64' }
        [pscustomobject]@{ 'sort-version' = $Version; prefix = $Prefix; tag = $Tag }
    }

    function New-TestEntry {
        param([string]$Name, [string]$Scope = 'User', [string]$Child = 'x', [string]$Cache = '', [string]$Ver = '')
        [pscustomobject]@{
            DisplayName = $Name; Scope = $Scope; PSChildName = $Child
            BundleCachePath = $Cache; DisplayVersion = $Ver
        }
    }
}

Describe 'Select-PythonRuntime' {
    It '指定の系列で版が最大のものを選ぶ' {
        $r = Select-PythonRuntime -Version '3.15' -Runtimes @(
            (New-TestRuntime '3.15.1'), (New-TestRuntime '3.15.10'), (New-TestRuntime '3.16.0'), (New-TestRuntime '3.15.2'))
        $r.'sort-version' | Should -Be '3.15.10'
    }

    It '別の系列 (3.1 と 3.15) を取り違えない' {
        Select-PythonRuntime -Version '3.1' -Runtimes @(New-TestRuntime '3.15.2') | Should -BeNullOrEmpty
    }

    It '同じ系列でも 32-bit / arm64 / free-threaded は選ばない' {
        $r = Select-PythonRuntime -Version '3.15' -Runtimes @(
            (New-TestRuntime '3.15.2' -Prefix 'C:\py\64'),
            (New-TestRuntime '3.15.3' -Prefix 'C:\py\32' -Tag '3.15-32'),
            (New-TestRuntime '3.15.3' -Prefix 'C:\py\arm' -Tag '3.15-arm64'),
            (New-TestRuntime '3.15.3' -Prefix 'C:\py\t' -Tag '3.15t-64'))
        $r.prefix | Should -Be 'C:\py\64'
    }

    It '空や $null なら $null' {
        Select-PythonRuntime -Version '3.15' -Runtimes @() | Should -BeNullOrEmpty
        Select-PythonRuntime -Version '3.15' -Runtimes $null | Should -BeNullOrEmpty
    }
}

Describe 'Get-PythonLegacyBundle' {
    It '従来の bundle だけを拾い、Tag を PEP 514 の形にする' {
        Mock Get-PythonUninstallEntry {
            @(
                (New-TestEntry 'Python 3.13.17 (64-bit)' -Cache 'C:\cache\python-3.13.17-amd64.exe')
                (New-TestEntry 'Python 3.12.10 (32-bit)' -Scope 'Machine' -Cache 'C:\cache\python-3.12.10.exe')
                (New-TestEntry 'Python 3.15.2' -Child 'pymanager-pythoncore-3.15-64')
                (New-TestEntry 'Python 3.13.17 Core Interpreter (64-bit)' -Child '{A}')
                (New-TestEntry 'Python Launcher' -Child '{B}')
            )
        }
        $b = @(Get-PythonLegacyBundle)
        $b.Count | Should -Be 2
        $b[0].Tag | Should -Be '3.13'
        $b[0].Version | Should -Be '3.13.17'
        $b[0].Scope | Should -Be 'User'
        $b[1].Tag | Should -Be '3.12-32'
        $b[1].Scope | Should -Be 'Machine'
    }

    It 'bundle の exe の場所が無い登録は拾わない' {
        Mock Get-PythonUninstallEntry { @(New-TestEntry 'Python 3.13.17 (64-bit)') }
        @(Get-PythonLegacyBundle).Count | Should -Be 0
    }
}

Describe 'Get-PythonLegacyLauncher' {
    It 'ProductCode を持つ Python Launcher だけを拾う' {
        Mock Get-PythonUninstallEntry {
            @(
                (New-TestEntry 'Python Launcher' -Scope 'Machine' -Child '{11111111-2222-3333-4444-555555555555}' -Ver '3.13.17150.1013')
                (New-TestEntry 'Python Launcher' -Child 'not-a-guid')
                (New-TestEntry 'Python 3.15.2' -Child 'pymanager-pythoncore-3.15-64')
            )
        }
        $l = @(Get-PythonLegacyLauncher)
        $l.Count | Should -Be 1
        $l[0].Scope | Should -Be 'Machine'
        $l[0].Version | Should -Be '3.13.17150.1013'
    }
}

Describe 'Install-Python' {
    BeforeEach {
        Mock Test-Cmd { $true } -ParameterFilter { $Name -eq 'pymanager' }
        Mock Remove-PythonLegacyInstall {}
        Mock Write-Ok {}
        Mock Write-Info {}
        Mock Write-Fail {}
    }

    It '未導入なら install を呼び、撤去へ進む' {
        $script:installed = $false
        Mock Get-PythonManagerJson { if ($script:installed) { , @(New-TestRuntime '3.15.2') } else { , @() } }
        Mock Invoke-PythonManager { $script:installed = $true; 0 }
        Install-Python -Version '3.15' -RemoveLegacy
        Should -Invoke Invoke-PythonManager -Times 1 -ParameterFilter { ($Arguments -join ' ') -eq 'install 3.15' }
        Should -Invoke Write-Ok -ParameterFilter { $Msg -eq 'Python: 3.15.2' }
        Should -Invoke Remove-PythonLegacyInstall -Times 1 -ParameterFilter { $KeepDir -contains 'C:\py\pythoncore' }
    }

    It '導入済みなら install --update を呼び、版の変化を出す' {
        $script:ver = '3.15.1'
        Mock Get-PythonManagerJson { , @(New-TestRuntime $script:ver) }
        Mock Invoke-PythonManager { $script:ver = '3.15.2'; 0 }
        Install-Python -Version '3.15'
        Should -Invoke Invoke-PythonManager -Times 1 -ParameterFilter { ($Arguments -join ' ') -eq 'install --update 3.15' }
        Should -Invoke Write-Ok -ParameterFilter { $Msg -eq 'Python: 3.15.1 → 3.15.2' }
        Should -Invoke Remove-PythonLegacyInstall -Times 0
    }

    It 'pymanager が失敗したら撤去しない' {
        Mock Get-PythonManagerJson { , @() }
        Mock Invoke-PythonManager { 1 }
        Install-Python -Version '3.15' -RemoveLegacy
        Should -Invoke Write-Fail -Times 1
        Should -Invoke Remove-PythonLegacyInstall -Times 0
    }

    It 'pymanager が 0 を返しても、入ったことを確かめられなければ撤去しない' {
        Mock Get-PythonManagerJson { , @() }
        Mock Invoke-PythonManager { 0 }
        Install-Python -Version '3.15' -RemoveLegacy
        Should -Invoke Write-Fail -Times 1
        Should -Invoke Remove-PythonLegacyInstall -Times 0
    }

    It 'pymanager が無ければ何もしない' {
        Mock Test-Cmd { $false } -ParameterFilter { $Name -eq 'pymanager' }
        Mock Invoke-PythonManager { 0 }
        Install-Python -Version '3.15' -RemoveLegacy
        Should -Invoke Invoke-PythonManager -Times 0
        Should -Invoke Write-Fail -Times 1
    }

    It "版が 'X.Y' の形でなければ何もしない" {
        Mock Invoke-PythonManager { 0 }
        Install-Python -Version '3.15.2'
        Should -Invoke Invoke-PythonManager -Times 0
        Should -Invoke Write-Fail -Times 1
    }
}

Describe 'Remove-PythonLegacyInstall' {
    BeforeEach {
        Mock Write-Ok {}
        Mock Write-Info {}
        Mock Write-Warn {}
        Mock Write-Fail {}
        Mock Update-SessionPath {}
        Mock Clear-PythonLegacyDir {}
        # 登録の走査は Get-PythonLegacyBundle / Get-PythonLegacyLauncher のモックが受け持つ。
        Mock Get-PythonUninstallEntry { @() }
        Mock Get-PythonPep514InstallPath { 'C:\Users\u\AppData\Local\Programs\Python\Python313' }
        Mock Test-Path { $true } -ParameterFilter { $LiteralPath -like 'C:\cache\*' }
    }

    It 'ユーザー向けの bundle は昇格なしで消し、消えた後に launcher も消す' {
        Mock Test-IsElevated { $true }
        $script:bundleLeft = $true
        Mock Get-PythonLegacyBundle {
            if ($script:bundleLeft) {
                @([pscustomobject]@{ DisplayName = 'Python 3.13.17 (64-bit)'; Tag = '3.13'; Scope = 'User'; BundleCachePath = 'C:\cache\p.exe' })
            } else { @() }
        }
        Mock Invoke-PythonBundleUninstall { $script:bundleLeft = $false; 0 }
        Mock Get-PythonLegacyLauncher { @([pscustomobject]@{ ProductCode = '{L}'; Version = '3.13'; Scope = 'Machine' }) }
        Mock Invoke-MsiUninstall { 0 }
        Remove-PythonLegacyInstall -KeepDir @('C:\Users\u\AppData\Local\Python\pythoncore-3.15-64')
        Should -Invoke Invoke-PythonBundleUninstall -Times 1
        Should -Invoke Clear-PythonLegacyDir -Times 1 -ParameterFilter { $Dir -like '*\Python313' }
        Should -Invoke Invoke-MsiUninstall -Times 1
    }

    It '昇格していなければ全ユーザー向けの launcher は消さずに警告する' {
        Mock Test-IsElevated { $false }
        Mock Get-PythonLegacyBundle { @() }
        Mock Get-PythonLegacyLauncher { @([pscustomobject]@{ ProductCode = '{L}'; Version = '3.13'; Scope = 'Machine' }) }
        Mock Invoke-MsiUninstall { 0 }
        Remove-PythonLegacyInstall
        Should -Invoke Invoke-MsiUninstall -Times 0
        Should -Invoke Write-Warn -Times 1
    }

    It '昇格していなければ全ユーザー向けの bundle は消さず、bundle が残るので launcher も消さない' {
        Mock Test-IsElevated { $false }
        Mock Get-PythonLegacyBundle {
            @([pscustomobject]@{ DisplayName = 'Python 3.13.17 (64-bit)'; Tag = '3.13'; Scope = 'Machine'; BundleCachePath = 'C:\cache\p.exe' })
        }
        Mock Invoke-PythonBundleUninstall { 0 }
        Mock Get-PythonLegacyLauncher { @([pscustomobject]@{ ProductCode = '{L}'; Version = '3.13'; Scope = 'User' }) }
        Mock Invoke-MsiUninstall { 0 }
        Remove-PythonLegacyInstall
        Should -Invoke Invoke-PythonBundleUninstall -Times 0
        Should -Invoke Invoke-MsiUninstall -Times 0
    }

    It 'bundle の削除に失敗したら、インストール先を片付けず launcher も消さない' {
        Mock Test-IsElevated { $true }
        Mock Get-PythonLegacyBundle {
            @([pscustomobject]@{ DisplayName = 'Python 3.13.17 (64-bit)'; Tag = '3.13'; Scope = 'User'; BundleCachePath = 'C:\cache\p.exe' })
        }
        Mock Invoke-PythonBundleUninstall { 1603 }
        Mock Get-PythonLegacyLauncher { @([pscustomobject]@{ ProductCode = '{L}'; Version = '3.13'; Scope = 'User' }) }
        Mock Invoke-MsiUninstall { 0 }
        Remove-PythonLegacyInstall
        Should -Invoke Write-Fail -Times 1
        Should -Invoke Clear-PythonLegacyDir -Times 0
        Should -Invoke Invoke-MsiUninstall -Times 0
    }

    It 'bundle の exe が無ければ、削除せず警告で手動の対処を案内する' {
        Mock Test-IsElevated { $true }
        Mock Get-PythonLegacyBundle {
            @([pscustomobject]@{ DisplayName = 'Python 3.13.17 (64-bit)'; Tag = '3.13'; Scope = 'User'; BundleCachePath = 'D:\gone\p.exe' })
        }
        Mock Test-Path { $false } -ParameterFilter { $LiteralPath -like 'D:\gone\*' }
        Mock Invoke-PythonBundleUninstall { 0 }
        Mock Get-PythonLegacyLauncher { @() }
        Remove-PythonLegacyInstall
        Should -Invoke Invoke-PythonBundleUninstall -Times 0
        Should -Invoke Write-Fail -Times 0
        Should -Invoke Write-Warn -Times 1 -ParameterFilter { $Msg -like '*Python.Python.3.13*' }
    }

    It '全ユーザー向けの bundle を消したら、システムの PATH を片付ける' {
        Mock Test-IsElevated { $true }
        $script:bundleLeft = $true
        Mock Get-PythonLegacyBundle {
            if ($script:bundleLeft) {
                @([pscustomobject]@{ DisplayName = 'Python 3.13.17 (64-bit)'; Tag = '3.13'; Scope = 'Machine'; BundleCachePath = 'C:\cache\p.exe' })
            } else { @() }
        }
        Mock Invoke-PythonBundleUninstall { $script:bundleLeft = $false; 0 }
        Mock Get-PythonLegacyLauncher { @() }
        Remove-PythonLegacyInstall
        Should -Invoke Clear-PythonLegacyDir -Times 1 -ParameterFilter { $Scope -eq 'Machine' }
    }

    It 'インストール先が Install Manager の場所と同じなら片付けない' {
        Mock Test-IsElevated { $true }
        Mock Get-PythonPep514InstallPath { 'C:\py\pythoncore-3.15-64' }
        $script:bundleLeft = $true
        Mock Get-PythonLegacyBundle {
            if ($script:bundleLeft) {
                @([pscustomobject]@{ DisplayName = 'Python 3.15.1 (64-bit)'; Tag = '3.15'; Scope = 'User'; BundleCachePath = 'C:\cache\p.exe' })
            } else { @() }
        }
        Mock Invoke-PythonBundleUninstall { $script:bundleLeft = $false; 0 }
        Mock Get-PythonLegacyLauncher { @() }
        Remove-PythonLegacyInstall -KeepDir @('C:\py\pythoncore-3.15-64\')
        Should -Invoke Clear-PythonLegacyDir -Times 0
    }
}

Describe 'Clear-PythonLegacyDir' {
    BeforeEach {
        Mock Write-Ok {}
        Mock Write-Warn {}
        Mock Remove-PathEntry { $true }
    }

    It 'ファイルの無いインストール先は消し、PATH から本体と Scripts を外す' {
        $dir = Join-Path $TestDrive 'Python313'
        New-Item -ItemType Directory -Force -Path (Join-Path $dir 'Lib\site-packages') | Out-Null
        Clear-PythonLegacyDir -Dir $dir
        Test-Path -LiteralPath $dir | Should -BeFalse
        Should -Invoke Remove-PathEntry -Times 1 -ParameterFilter { $Path -eq $dir }
        Should -Invoke Remove-PathEntry -Times 1 -ParameterFilter { $Path -eq (Join-Path $dir 'Scripts') }
    }

    It 'ファイルが残っていればフォルダも PATH も残す' {
        $dir = Join-Path $TestDrive 'Python312'
        New-Item -ItemType Directory -Force -Path (Join-Path $dir 'Lib\site-packages') | Out-Null
        Set-Content -LiteralPath (Join-Path $dir 'Lib\site-packages\mine.py') -Value 'x'
        Clear-PythonLegacyDir -Dir $dir
        Test-Path -LiteralPath $dir | Should -BeTrue
        Should -Invoke Remove-PathEntry -Times 0
        Should -Invoke Write-Warn -Times 1
    }

    It 'インストール先が既に無ければ PATH だけを外す' {
        Clear-PythonLegacyDir -Dir (Join-Path $TestDrive 'Python311')
        Should -Invoke Remove-PathEntry -Times 2
    }
}
