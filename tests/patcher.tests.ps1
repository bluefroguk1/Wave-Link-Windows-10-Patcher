# Checks the patcher's own logic without installing anything. Run: .\tests\patcher.tests.ps1
$ErrorActionPreference = 'Stop'

$errors = $null
$script = Join-Path (Split-Path $PSScriptRoot) 'wavelink_win10_patcher.ps1'
$ast = [System.Management.Automation.Language.Parser]::ParseFile($script, [ref]$null, [ref]$errors)
if ($errors) { throw "Syntax errors: $($errors -join "`n")" }

# Load only the functions, so the installer itself never runs
$ast.EndBlock.Statements |
    Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] } |
    ForEach-Object { . ([scriptblock]::Create($_.Extent.Text)) }

function Check([string]$Name, [bool]$Ok) {
    if (-not $Ok) { throw "FAILED: $Name" }
    Write-Host "ok - $Name"
}

# Trimmed from the Wave Link 3.5.0.5259 manifest
$xml = @'
<Package>
  <Identity Name="Elgato.WaveLink" Publisher="CN=&quot;Corsair Memory, Inc.&quot;, C=US" Version="3.5.0.5259" ProcessorArchitecture="x64" />
  <Dependencies>
    <TargetDeviceFamily Name="Windows.Universal" MinVersion="10.0.22000.0" MaxVersionTested="10.0.22621.0" />
    <TargetDeviceFamily Name="Windows.Desktop" MinVersion="10.0.22000.0" MaxVersionTested="10.0.26100.0" />
    <PackageDependency Name="Microsoft.VCLibs.140.00.UWPDesktop" MinVersion="14.0.33728.0" Publisher="CN=Microsoft" />
    <PackageDependency Name="Microsoft.WindowsAppRuntime.2" MinVersion="2.4.0.0" Publisher="CN=Microsoft" />
  </Dependencies>
</Package>
'@

$patched = [xml](Edit-Manifest $xml)
Check 'both Windows version checks are lowered' (@($patched.Package.Dependencies.TargetDeviceFamily | Where-Object MinVersion -eq '10.0.19041.0').Count -eq 2)
Check 'only the app publisher is replaced' ($patched.Package.Identity.Publisher -eq 'CN=WaveLinkPatched' -and $patched.Package.Dependencies.PackageDependency[0].Publisher -eq 'CN=Microsoft')

$deps = Get-ManifestDependencies ([xml]$xml)
Check 'dependency versions come from the manifest' ($deps.Count -eq 2 -and $deps['Microsoft.WindowsAppRuntime.2'] -eq [version]'2.4.0.0')

function Get-AppxPackage { $script:packages }
$script:packages = @([pscustomobject]@{ Version = '2.10.0.0'; Architecture = 'X64' }, [pscustomobject]@{ Version = '2.11.0.0'; Architecture = 'X86' })
Check 'runtime 2.10 counts as newer than 2.4' ((Get-InstalledDependency 'x' '2.4.0.0').Version -eq '2.10.0.0')
Check 'runtime 2.10 is older than 2.11, and x86 is ignored' ($null -eq (Get-InstalledDependency 'x' '2.11.0.0'))

$new = '{"name":"Elgato Wave Link Driver New Installations","drivers":[{"version":"3.0.0.508"}]}'
$main = '{"name":"Elgato Wave Link Driver","drivers":[{"version":"3.0.0.99"},{"version":"3.0.0.466"}]}'
Check 'the driver Wave Link uses is preferred' ((Select-Driver ("{`"appDevices`":[$new,$main]}" | ConvertFrom-Json)).version -eq '3.0.0.466')
Check 'the other driver entry is the fallback' ((Select-Driver ("{`"appDevices`":[$new]}" | ConvertFrom-Json)).version -eq '3.0.0.508')
Check 'an empty driver list returns nothing' ($null -eq (Select-Driver ('{"appDevices":[]}' | ConvertFrom-Json)))

if ($env:OS -eq 'Windows_NT') {
    $temp = Join-Path $env:TEMP ('patcher_test_' + [guid]::NewGuid().ToString('N'))
    $oldLocalAppData = $env:LOCALAPPDATA
    try {
        $target = Join-Path $temp 'patched'; $link = Join-Path $temp 'official'
        New-Item -ItemType Directory -Path $target, $link | Out-Null
        Set-Content (Join-Path $link 'old.txt') 'old settings'
        
        Set-DataFolderLink $link $target
        Check 'an old data folder is renamed and linked' ((Get-Item $link).LinkType -eq 'Junction' -and (Test-Path (Join-Path $temp 'official_old_*\old.txt')))
        Set-DataFolderLink $link $target
        Check 'linking twice changes nothing' (@(Get-ChildItem $temp).Count -eq 3)
        
        $env:LOCALAPPDATA = Join-Path $temp 'local'
        $state = Join-Path $env:LOCALAPPDATA 'Packages\Old\LocalState'
        $root = Join-Path $env:LOCALAPPDATA 'WaveLinkPatcher'; $backup = Join-Path $root 'settings_backup'
        New-Item -ItemType Directory -Path $state | Out-Null
        Set-Content (Join-Path $state 'a.json') '1'
        Backup-Settings 'Old' $root $backup
        Check 'settings are backed up' (Test-Path (Join-Path $backup 'LocalState\a.json'))
        Backup-Settings 'Old' $root $backup
        Check 'an unrestored backup is kept' (Test-Path (Join-Path $root 'unrestored_*\LocalState\a.json'))
        
        $message = try { Invoke-Tool "$env:SystemRoot\System32\cmd.exe" @('/c', 'echo the reason& exit 5') 'Tool failed' } catch { "$_" }
        Check 'tool failures show the reason' ($message -match 'exit code 5' -and $message -match 'the reason')
    } finally {
        $env:LOCALAPPDATA = $oldLocalAppData
        Remove-Item $temp -Recurse -Force -ErrorAction SilentlyContinue
    }
}
Write-Host "All checks passed"
