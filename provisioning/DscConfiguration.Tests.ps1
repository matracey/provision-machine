BeforeAll {
    . (Join-Path $PSScriptRoot 'DscConfiguration.ps1')
    if (-not $env:PROVISION_TEST_DSC) { throw 'Set PROVISION_TEST_DSC to the pinned DSC executable.' }
    $script:executable = $env:PROVISION_TEST_DSC
}

Describe 'DSC configuration selection' {
    BeforeAll {
        $script:manifest = Join-Path $TestDrive 'work.winget'
        New-Item -ItemType Directory -Path (Join-Path $TestDrive 'modules') | Out-Null
        $resources = foreach ($name in @('first', 'second')) {
            Set-Content -LiteralPath (Join-Path $TestDrive "modules\$name.dsc.yaml") -Value 'resources: []'
            @{ name = $name; type = 'Microsoft.DSC/Include'; properties = @{ configurationFile = "./modules/$name.dsc.yaml" } }
        }
        @{ resources = @($resources) } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $manifest
    }
    It 'filters Includes and resolves paths before passing configuration on stdin' {
        $document = Get-DscConfiguration -Path $manifest -Executable $executable -Only second.dsc.yaml
        $document.resources.Count | Should -Be 1
        $document.resources[0].properties.configurationFile | Should -Be (Join-Path $TestDrive 'modules\second.dsc.yaml')
    }
    It 'also parses YAML through the bundled converter' {
        $path = Join-Path $TestDrive 'example.dsc.yaml'
        Set-Content -LiteralPath $path -Value "resources:`n  - name: Example`n    type: Microsoft.DSC.Debug/Echo"
        $document = Read-DscDocument -Path $path -Executable $executable
        $document.resources[0].name | Should -Be Example
    }
    It 'rejects unknown modules instead of silently running the full configuration' {
        { Get-DscConfiguration -Path $manifest -Executable $executable -Only typo.dsc.yaml } | Should -Throw '*Unknown included module*'
    }
    It 'rejects an empty selection' {
        { Get-DscConfiguration -Path $manifest -Executable $executable -Skip first.dsc.yaml, second.dsc.yaml } | Should -Throw '*No DSC resources*'
    }
    It 'splits user and elevated modules while preserving manifest order' {
        $selection = Split-DscConfigurationModules -Path $manifest -Executable $executable `
            -UserModules first.dsc.yaml
        $selection.User | Should -Be @('first.dsc.yaml')
        $selection.Elevated | Should -Be @('second.dsc.yaml')
    }
    It 'applies Only and Skip before splitting execution phases' {
        $selection = Split-DscConfigurationModules -Path $manifest -Executable $executable `
            -Only second.dsc.yaml -Skip @() -UserModules first.dsc.yaml
        $selection.User.Count | Should -Be 0
        $selection.Elevated | Should -Be @('second.dsc.yaml')
    }
    It 'rejects root resources that cannot be assigned to an execution phase' {
        $path = Join-Path $TestDrive 'mixed.winget'
        @{ resources = @(
            @{ name = 'Include'; type = 'Microsoft.DSC/Include'; properties = @{ configurationFile = './modules/first.dsc.yaml' } }
            @{ name = 'Echo'; type = 'Microsoft.DSC.Debug/Echo'; properties = @{ output = 'fixture' } }
        ) } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $path
        { Split-DscConfigurationModules -Path $path -Executable $executable -UserModules first.dsc.yaml } |
            Should -Throw '*only Include resources*'
    }
}

Describe 'DSC module failure isolation' {
    BeforeEach {
        $script:moduleLogs = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        Mock Get-DscConfiguration { @{ resources = @(@{ name = $Only[0] }) } }
        Mock Invoke-DscConfiguration {
            if ($Configuration.resources[0].name -eq 'broken.dsc.yaml') { throw 'Fixture resource failed.' }
            [pscustomobject]@{
                Status = if ($Operation -eq 'test') { 'DRIFT' } else { 'OK' }
                ExitCode = if ($Operation -eq 'test') { 2 } else { 0 }
                ResultPath = Join-Path $LogRoot 'result.json'
            }
        }
        Mock Write-Warning {}
    }

    It 'continues after failure and persists all outcomes with failure taking precedence over drift' {
        $result = Invoke-DscConfigurationModules -Path fixture.winget -Executable $executable `
            -Modules broken.dsc.yaml, healthy.dsc.yaml -Operation test -LogRoot $moduleLogs
        $result.ExitCode | Should -Be 1
        $result.Modules.Module | Should -Be @('broken.dsc.yaml', 'healthy.dsc.yaml')
        $result.Modules.Status | Should -Be @('FAILED', 'DRIFT')
        $summary = Get-Content -LiteralPath $result.ResultPath -Raw | ConvertFrom-Json
        $summary[0].Error | Should -Be 'Fixture resource failed.'
        $summary[1].Status | Should -Be 'DRIFT'
        Should -Invoke Write-Warning -ParameterFilter { $Message -like '*broken.dsc.yaml*' } -Times 2 -Exactly
    }

    It 'continues when loading an individual module fails' {
        Mock Get-DscConfiguration {
            if ($Only[0] -eq 'broken.dsc.yaml') { throw 'Invalid module.' }
            @{ resources = @(@{ name = $Only[0] }) }
        }
        $result = Invoke-DscConfigurationModules -Path fixture.winget -Executable $executable `
            -Modules broken.dsc.yaml, healthy.dsc.yaml -Operation set -LogRoot $moduleLogs
        $result.Modules.Status | Should -Be @('FAILED', 'OK')
        $result.ExitCode | Should -Be 1
        Should -Invoke Invoke-DscConfiguration -Times 1 -Exactly
    }

    It 'preserves success and drift exit codes and forwards preview' {
        $result = Invoke-DscConfigurationModules -Path fixture.winget -Executable $executable `
            -Modules healthy.dsc.yaml -Operation set -LogRoot $moduleLogs -Preview
        $result.ExitCode | Should -Be 0
        Should -Invoke Invoke-DscConfiguration -Times 1 -Exactly -ParameterFilter { $Preview }
        @(Get-Content -LiteralPath $result.ResultPath -Raw | ConvertFrom-Json).Count | Should -Be 1
        $result = Invoke-DscConfigurationModules -Path fixture.winget -Executable $executable `
            -Modules healthy.dsc.yaml -Operation test -LogRoot $moduleLogs
        $result.ExitCode | Should -Be 2
        Should -Invoke Write-Warning -Times 0
    }
}

Describe 'WSL execution context' {
    BeforeAll {
        $tokens = $errors = $null
        $launcher = [System.Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $PSScriptRoot 'Apply-Configuration.ps1'), [ref]$tokens, [ref]$errors)
        $assignment = $launcher.Find({
            param($node)
            $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and
                $node.Left.Extent.Text -eq '$userModules'
        }, $true)
        $script:userModules = @($assignment.Right.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.StringConstantExpressionAst]
        }, $true) | ForEach-Object Value)
    }

    It 'runs WSL elevated and leaves user packages unelevated for <Context>' -ForEach @(
        @{ Context = 'work' }
        @{ Context = 'personal' }
    ) {
        $manifest = Join-Path $PSScriptRoot "..\winget\$Context.winget"
        $selection = Split-DscConfigurationModules -Path $manifest -Executable $executable `
            -UserModules $userModules
        $selection.User | Should -Contain 'packages-common.dsc.yaml'
        $selection.User | Should -Contain "packages-$Context.dsc.yaml"
        $elevated = Get-DscConfiguration -Path $manifest -Executable $executable `
            -Only $selection.Elevated
        $user = Get-DscConfiguration -Path $manifest -Executable $executable -Only $selection.User
        foreach ($phase in @(
            @{ Configuration = $elevated; Expected = 1 }
            @{ Configuration = $user; Expected = 0 }
        )) {
            $packages = @(
                foreach ($include in $phase.Configuration.resources) {
                    $document = Read-DscDocument -Path $include.properties.configurationFile -Executable $executable
                    $document.resources | Where-Object { $_.type -eq 'Microsoft.WinGet/Package' -and $_.properties.id -eq 'Microsoft.WSL' }
                }
            )
            $packages.Count | Should -Be $phase.Expected
        }
    }
}

Describe 'DSC result interpretation' {
    It 'finds drift inside nested Include results' {
        Test-DscDrift @(@{ result = @(@{ result = @{ inDesiredState = $false } }) }) | Should -BeTrue
    }
    It 'does not interpret resource payload fields as DSC status' {
        Test-DscDrift @(@{ result = @{
            inDesiredState = $true
            actualState = @{ output = @{ inDesiredState = $false } }
        } }) | Should -BeFalse
    }
    BeforeEach {
        $script:stub = Join-Path $TestDrive 'dsc-stub.ps1'
        $script:logs = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    }
    It 'reports drift from JSON even when the process exits successfully' {
        Set-Content $stub @'
$null = @($input)
$global:LASTEXITCODE = 0
'{"hadErrors":false,"results":[{"result":{"inDesiredState":false}}]}'
'@
        $result = Invoke-DscConfiguration -Executable $stub -Configuration @{ resources = @() } -Operation test -LogRoot $logs
        $result.Status | Should -Be 'DRIFT'
        $result.ExitCode | Should -Be 2
        Test-Path $result.ResultPath | Should -BeTrue
    }
    It 'does not classify a failed process as drift' {
        Set-Content $stub '$null = @($input); $global:LASTEXITCODE = 2'
        { Invoke-DscConfiguration -Executable $stub -Configuration @{} -Operation test -LogRoot $logs } | Should -Throw '*exit code 2*'
    }
    It 'rejects error results even with a zero process exit code' {
        Set-Content $stub '$null = @($input); $global:LASTEXITCODE = 0; ''{"hadErrors":true,"results":[]}'''
        { Invoke-DscConfiguration -Executable $stub -Configuration @{} -Operation test -LogRoot $logs } | Should -Throw '*resource errors*'
    }
    It 'rejects success-shaped invalid output' {
        Set-Content $stub '$null = @($input); $global:LASTEXITCODE = 0; ''{}'''
        { Invoke-DscConfiguration -Executable $stub -Configuration @{} -Operation get -LogRoot $logs } | Should -Throw '*invalid configuration result*'
    }

    It 'checks nested command exit <Actual> against expected <Expected>' -ForEach @(
        @{ Expected = 0; Actual = 37 }
        @{ Expected = 37; Actual = 37 }
        @{ Expected = 37; Actual = 0 }
        @{ Expected = 0; Actual = 0 }
    ) {
        $before = @{}
        $after = @{}
        if ($Expected -ne 0) { $before.exitCode = $Expected }
        if ($Actual -ne 0) { $after.exitCode = $Actual }
        $payload = @{
            hadErrors = $false
            results = @(@{ type = 'Microsoft.DSC/Include'; result = @(@{
                name = 'Fixture'; type = 'Microsoft.DSC.Transitional/RunCommandOnSet'
                result = @{ beforeState = $before; afterState = $after }
            }) })
        } | ConvertTo-Json -Depth 10 -Compress
        Set-Content $stub "`$null = @(`$input); `$global:LASTEXITCODE = 0; '$payload'"
        if ($Actual -ne $Expected) {
            { Invoke-DscConfiguration -Executable $stub -Configuration @{} -Operation set -LogRoot $logs } |
                Should -Throw "*exit code $Actual*"
        } else {
            (Invoke-DscConfiguration -Executable $stub -Configuration @{} -Operation set -LogRoot $logs).Status |
                Should -Be 'OK'
        }
    }

    It 'does not treat unrelated resource payload exit codes as command failures' {
        { Assert-DscCommandSuccess @(@{
            type = 'Microsoft.DSC.Debug/Echo'
            result = @{ beforeState = @{}; afterState = @{ exitCode = 37 } }
        }) } | Should -Not -Throw
    }
}

Describe 'Structured Gist delivery' {
    It 'reconstructs the paths used by native Includes' {
        Mock Invoke-RestMethod { [pscustomobject]@{ files = [pscustomobject]@{
            'winget__work.winget' = @{ raw_url = 'https://example.test/work' }
            'winget__modules__example.dsc.yaml' = @{ raw_url = 'https://example.test/module' }
            'winget__scripts__ExternalRepository.ps1' = @{ raw_url = 'https://example.test/helper' }
        } } }
        Mock Invoke-WebRequest { Set-Content -LiteralPath $OutFile -Value 'resources: []' }
        Save-DscBundle -Directory (Join-Path $TestDrive 'bundle') -GistId fixture
        Test-Path (Join-Path $TestDrive 'bundle\winget\work.winget') | Should -BeTrue
        Test-Path (Join-Path $TestDrive 'bundle\winget\modules\example.dsc.yaml') | Should -BeTrue
        Test-Path (Join-Path $TestDrive 'bundle\winget\scripts\ExternalRepository.ps1') | Should -BeTrue
    }
    It 'rejects paths escaping the download directory' {
        Mock Invoke-RestMethod { [pscustomobject]@{ files = [pscustomobject]@{
            'winget__..__..__escape.ps1' = @{ raw_url = 'https://example.test/escape' }
        } } }
        Mock Invoke-WebRequest {}
        { Save-DscBundle -Directory (Join-Path $TestDrive 'unsafe') -GistId fixture } | Should -Throw '*Invalid path*'
        Should -Invoke Invoke-WebRequest -Times 0
    }
}
