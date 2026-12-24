# Checks the patcher's own logic without installing anything. Run: .\tests\patcher.tests.ps1
# Add -Installer <path to the Wave Link .msix> to also check its signature and patch, repack and sign a copy of it.
param([string]$Installer)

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

function Test-Throws([scriptblock]$Code, [string]$Message) {
    try { & $Code | Out-Null } catch { return "$_" -match $Message }
    return $false
}

$official = [pscustomobject]@{ Version = '3.4.0.4650'; Publisher = 'CN="Corsair Memory, Inc.", C=US' }
$ours = [pscustomobject]@{ Version = '3.4.0.4650'; Publisher = 'CN=WaveLinkPatched' }
Check 'nothing installed means install' ((Get-InstallAction @() '3.5.0.5259') -eq 'Install')
Check 'an older patched install is updated in place' ((Get-InstallAction @($ours) '3.5.0.5259') -eq 'Update')
Check 'any other older install is replaced' ((Get-InstallAction @($official) '3.5.0.5259') -eq 'Replace')
Check 'the same version only finishes the setup' ((Get-InstallAction @($ours) '3.4.0.4650') -eq 'Finish')
Check 'a downgrade is refused' (Test-Throws { Get-InstallAction @($ours) '3.3.0.4529' } 'newer than')
Check 'two installs are refused' (Test-Throws { Get-InstallAction @($ours, $official) '3.5.0.5259' } 'More than one')

$script:packages = @()
Check 'packages this script can install are fine' (@(Get-UnavailableDependencies $deps).Count -eq 0)
$tooNew = @{ 'Microsoft.VCLibs.140.00.UWPDesktop' = [version]'14.0.40000.0' }
Check 'a package newer than the download is refused up front' ((Get-UnavailableDependencies $tooNew) -eq 'Microsoft.VCLibs.140.00.UWPDesktop 14.0.40000.0')
Check 'an unknown package is refused up front' ((Get-UnavailableDependencies @{ Other = [version]'1.0' }) -eq 'Other 1.0')
$script:packages = @([pscustomobject]@{ Version = '14.0.40000.0'; Architecture = 'X64' })
Check 'a newer package that is already installed is fine' (@(Get-UnavailableDependencies $tooNew).Count -eq 0)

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
        Set-Content (Join-Path $target 'new.txt') 'new settings'
        Set-DataFolderLink $link $target
        Check 'linking twice keeps the link and the settings' (@(Get-ChildItem $temp).Count -eq 3 -and (Test-Path (Join-Path $link 'new.txt')))
        
        $env:LOCALAPPDATA = Join-Path $temp 'local'
        $state = Join-Path $env:LOCALAPPDATA 'Packages\Old\LocalState'
        $root = Join-Path $env:LOCALAPPDATA 'WaveLinkPatcher'; $backup = Join-Path $root 'settings_backup'
        New-Item -ItemType Directory -Path $state | Out-Null
        Set-Content (Join-Path $state 'a.json') '1'
        Set-Content (Join-Path $state 'Settings.json') 'old settings'
        Backup-Settings 'Old' $root $backup
        Check 'settings are backed up' (Test-Path (Join-Path $backup 'LocalState\a.json'))
        Backup-Settings 'Old' $root $backup
        Check 'an unrestored backup is kept' (Test-Path (Join-Path $root 'unrestored_*\LocalState\a.json'))
        
        # The backup from above, against a patched install whose settings are newer than it, then older
        $live = Join-Path $temp 'live'
        $liveFile = Join-Path $live 'LocalState\a.json'
        New-Item -ItemType Directory -Path (Split-Path $liveFile) | Out-Null
        Set-Content $liveFile 'live'
        (Get-Item $liveFile).LastWriteTime = (Get-Date).AddHours(1)
        Remove-Item (Join-Path $root 'unrestored_*') -Recurse -Force
        Restore-Settings $root $backup $live $true
        Check 'newer settings are not overwritten by an old backup' ((Get-Content $liveFile) -eq 'live')
        Check 'the backup that was not restored is kept' (Test-Path (Join-Path $root 'unrestored_*\LocalState\a.json'))
        Backup-Settings 'Old' $root $backup
        (Get-Item $liveFile).LastWriteTime = (Get-Date).AddHours(-1)
        # What Wave Link writes when it is only opened, plus a cache file
        foreach ($name in 'LocalState\Logs\new.log', 'LocalCache\new.bin', 'LocalState\Settings.json') {
            $path = Join-Path $live $name
            New-Item -ItemType Directory -Path (Split-Path $path) -Force | Out-Null
            [IO.File]::WriteAllText($path, $(if ($name -like '*.json') { '{}' } else { 'not a setting' }))
            (Get-Item $path).LastWriteTime = (Get-Date).AddHours(1)
        }
        Restore-Settings $root $backup $live $true
        Check 'only opening Wave Link does not stop a backup from being restored' ((Get-Content $liveFile) -eq '1' -and (Get-Content (Join-Path $live 'LocalState\Settings.json')) -eq 'old settings' -and -not (Test-Path $backup))
        
        $unsigned = Join-Path $temp 'unsigned.msix'
        Set-Content $unsigned 'not a real installer'
        Check 'an unsigned installer is refused' (Test-Throws { Assert-Signature $unsigned 'x' 'Corsair Memory, Inc.' } 'is not valid')
        Check 'a valid signature from someone else is refused' (Test-Throws { Assert-Signature "$PSHOME\powershell.exe" 'x' 'Corsair Memory, Inc.' } 'not from Corsair')
        
        # The elevated window uses -NoExit so errors stay readable. Curly quotes in the path must not break it.
        $odd = Join-Path $temp "Kibble$([char]0x2019)s 'files'"
        New-Item -ItemType Directory -Path $odd | Out-Null
        $copy = Join-Path $odd 'patcher.ps1'
        Copy-Item $script $copy
        $out = 'Write-Output "still open"' | & powershell.exe -NoExit -NoProfile -ExecutionPolicy Bypass -File $copy (Join-Path $odd 'missing.msix')
        Check 'the admin window stays open after an error' ("$out" -match 'does not exist' -and "$out" -match 'still open')
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $copy (Join-Path $odd 'missing.msix') | Out-Null
        Check 'a failure returns exit code 1' ($LASTEXITCODE -eq 1)
        
        if ($Installer) {
            Assert-Signature $Installer 'x' 'Corsair Memory, Inc.'
            Check 'the real installer has a valid Elgato signature' $true
            
            # The install test never downloads the SDK, because the test machine already has it
            $sdkSetup = Join-Path $temp 'winsdksetup.exe'
            $sdkUrl = [regex]::Match((Get-Content $script -Raw), "sdkUrl = '([^']+)'").Groups[1].Value
            Invoke-WebRequest -Uri $sdkUrl -OutFile $sdkSetup -UseBasicParsing
            Assert-Signature $sdkSetup 'x' 'Microsoft Corporation'
            Check 'the Windows SDK download has a valid Microsoft signature' $true
            
            $sdk = Find-WinSDKFolder
            if (-not $sdk) { throw 'The Windows SDK is needed for -Installer' }
            $files = Join-Path $temp 'msix'; $repacked = Join-Path $temp 'patched.msix'
            Invoke-Tool "$sdk\makeappx.exe" @('unpack', '/p', $Installer, '/d', $files, '/o') 'Unpack failed'
            $manifest = Join-Path $files 'AppxManifest.xml'
            [IO.File]::WriteAllText($manifest, (Edit-Manifest ([IO.File]::ReadAllText($manifest))), [Text.Encoding]::UTF8)
            Invoke-Tool "$sdk\makeappx.exe" @('pack', '/d', $files, '/p', $repacked, '/o') 'Repack failed'
            try {
                $cert = New-SelfSignedCertificate -Type CodeSigningCert -Subject 'CN=WaveLinkPatched' -KeyUsage DigitalSignature -CertStoreLocation 'Cert:\CurrentUser\My'
                Invoke-Tool "$sdk\signtool.exe" @('sign', '/fd', 'SHA256', '/sha1', $cert.Thumbprint, $repacked) 'Signing failed'
                Check 'the installer can be patched, repacked and signed' ((Get-AuthenticodeSignature $repacked).SignerCertificate.Thumbprint -eq $cert.Thumbprint)
                Check 'a repacked copy is refused as input' (Test-Throws { Assert-Signature $repacked 'x' 'Corsair Memory, Inc.' } 'is not valid')
                
                # Trusting a certificate needs an administrator, so only do that on the throwaway test machine
                if ($env:CI) {
                    $cer = Join-Path $temp 'test.cer'
                    Export-Certificate -Cert $cert -FilePath $cer | Out-Null
                    Import-Certificate -FilePath $cer -CertStoreLocation 'Cert:\LocalMachine\TrustedPeople' | Out-Null
                }
            } finally {
                Remove-PatcherCertificates
            }
            $left = @(Get-ChildItem 'Cert:\CurrentUser\My', 'Cert:\LocalMachine\TrustedPeople' | Where-Object Subject -eq 'CN=WaveLinkPatched')
            Check 'no patcher certificate is left behind' ($left.Count -eq 0)
        }
        
        $message = try { Invoke-Tool "$env:SystemRoot\System32\cmd.exe" @('/c', 'echo the reason& exit 5') 'Tool failed' } catch { "$_" }
        Check 'tool failures show the reason' ($message -match 'exit code 5' -and $message -match 'the reason')
    } finally {
        $env:LOCALAPPDATA = $oldLocalAppData
        Remove-Item $temp -Recurse -Force -ErrorAction SilentlyContinue
    }
}
Write-Host "All checks passed"

# Otherwise the exit code of the tool that failed on purpose above would be reported
exit 0
