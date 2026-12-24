# Really installs Wave Link, so only run this on a throwaway PC: patches in an older version, then updates it.
# $Script is the .ps1, or the app's .exe, which is then used through its window like a person would.
# $Rerun also runs the update a second time, which the original script refuses to do.
param(
    [Parameter(Mandatory)][string]$Script,
    [Parameter(Mandatory)][string]$OldInstaller,
    [Parameter(Mandatory)][string]$NewInstaller,
    [switch]$Rerun
)
$ErrorActionPreference = 'Stop'
if (-not $env:CI) { throw 'This test changes the whole PC. Set $env:CI to 1 if this is a throwaway one.' }

$packages = Join-Path $env:LOCALAPPDATA 'Packages'
$failed = @()

function Check([string]$Name, [bool]$Ok) {
    if ($Ok) { Write-Host "ok - $Name" } else { Write-Host "FAILED: $Name" -ForegroundColor Red; $script:failed += $Name }
}

# Clicks through the app's window. Returns the exit code, the status line and the details it showed.
function Invoke-App([string]$Installer, [string]$Picture) {
    Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Windows.Forms, System.Drawing
    $ui = [System.Windows.Automation.AutomationElement]
    $app = Start-Process $Script -ArgumentList "`"$Installer`"" -PassThru
    $null = $app.Handle # without this, ExitCode stays empty
    
    $isApp = New-Object System.Windows.Automation.PropertyCondition($ui::ProcessIdProperty, $app.Id)
    for ($i = 0; -not ($window = $ui::RootElement.FindFirst('Children', $isApp)); $i++) {
        if ($i -ge 60) { throw 'The app window did not open' }
        Start-Sleep -Milliseconds 500
    }
    # The window can show up a moment before its buttons do
    $find = {
        param($Id)
        $hasId = New-Object System.Windows.Automation.PropertyCondition($ui::AutomationIdProperty, $Id)
        for ($i = 0; -not ($control = $window.FindFirst('Descendants', $hasId)); $i++) {
            if ($i -ge 20) {
                $seen = $window.FindAll('Descendants', [System.Windows.Automation.Condition]::TrueCondition) | ForEach-Object { "$($_.Current.AutomationId)=$($_.Current.Name)" }
                throw "The app window '$($window.Current.Name)' has no '$Id'. It has: $($seen -join ', ')"
            }
            Start-Sleep -Milliseconds 500
        }
        $control
    }
    $click = { param($Id) (& $find $Id).GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke() }
    
    & $click 'install'
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        Start-Sleep -Seconds 1
        $status = (& $find 'status').Current.Name
        if ($timer.Elapsed.TotalMinutes -gt 10) { $app.Kill(); throw "The app did not finish: $status" }
    } until ($status -match '^(Done|Not installed)')
    $details = (& $find 'log').GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).Current.Value
    
    $box = $window.Current.BoundingRectangle
    $bitmap = New-Object System.Drawing.Bitmap([int]$box.Width, [int]$box.Height)
    [System.Drawing.Graphics]::FromImage($bitmap).CopyFromScreen([int]$box.X, [int]$box.Y, 0, 0, $bitmap.Size)
    $bitmap.Save((Join-Path (Split-Path $Script) "$Picture.png"))
    
    & $click 'close'
    $app.WaitForExit()
    return [pscustomobject]@{ ExitCode = $app.ExitCode; Status = $status; Details = $details }
}

function Install-WaveLink([string]$Step, [string]$Installer, [string]$Version) {
    Write-Host "`n=== $Step ==="
    if ($Script -like '*.exe') {
        $app = Invoke-App $Installer $Step
        $output = $app.Details
        $exitCode = $app.ExitCode
        Write-Host "$output`n$($app.Status)"
        Check "${Step}: the app says it is done" ($app.Status -like 'Done*')
    } else {
        # The empty line answers the script's question about temporary files if it fails
        '' | & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $Script $Installer | Tee-Object -Variable output | Out-Host
        $exitCode = $LASTEXITCODE
    }
    
    Check "${Step}: the script finishes" ($exitCode -eq 0 -and "$output" -match 'Installation complete')
    $package = Get-AppxPackage -Name 'Elgato.WaveLink'
    Check "${Step}: the patched version is installed" ($package.Version -eq $Version -and $package.Publisher -eq 'CN=WaveLinkPatched')
    
    # Writing through Elgato's official folder has to end up in the patched app's own folder
    $probe = [guid]::NewGuid().ToString('N')
    Set-Content (Join-Path $packages "Elgato.WaveLink_g54w8ztgkx496\$probe") 'x' -ErrorAction Continue
    Check "${Step}: the official data folder leads to the patched one" ($package -and (Test-Path (Join-Path $packages "$($package.PackageFamilyName)\$probe")))
    
    $certs = @(Get-ChildItem 'Cert:\CurrentUser\My', 'Cert:\LocalMachine\TrustedPeople' | Where-Object Subject -eq 'CN=WaveLinkPatched')
    Check "${Step}: no patcher certificate is left behind" ($certs.Count -eq 0)
    
    $driver = @(Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' |
        Where-Object { $_.PSObject.Properties['DisplayName'] -and $_.DisplayName -eq 'Elgato Wave Link Driver' })
    Check "${Step}: the audio driver package is installed" ($driver.Count -gt 0)
    
    Start-Sleep -Seconds 15
    # Only shown, not checked: a server without sound or a normal desktop says little about a real PC
    Write-Host "Wave Link running: $(@(Get-Process | Where-Object { $_.Path -like '*Elgato.WaveLink*' }).Count -gt 0)"
    return $package
}

Write-Host "Windows $([Environment]::OSVersion.Version), PowerShell $($PSVersionTable.PSVersion)"

# Shows that this Windows really is too old for the official installer
$message = try { Add-AppxPackage -Path $OldInstaller; 'installed' } catch { "$_" }
Write-Host $message
Check 'Windows refuses the official installer' (-not (Get-AppxPackage -Name 'Elgato.WaveLink'))

if ($Script -like '*.exe') {
    $Script = (Resolve-Path $Script).ProviderPath
    
    $fake = Join-Path $env:TEMP "Kibble$([char]0x2019)s fake.msix"
    Set-Content -LiteralPath $fake 'not a real installer'
    $app = Invoke-App $fake 'Wrong file'
    Write-Host $app.Status
    Check 'the app explains why a wrong file is refused' ($app.Status -match "signature is not valid" -and $app.ExitCode -eq 1)
}

$package = Install-WaveLink 'Install 3.4' $OldInstaller '3.4.0.4650'
if ($package) {
    $setting = Join-Path $packages "$($package.PackageFamilyName)\LocalState\patcher_test.txt"
    Set-Content $setting 'my setting' -ErrorAction Continue
    
    $null = Install-WaveLink 'Update to 3.5' $NewInstaller '3.5.0.5259'
    Check 'settings survive the update' ((Test-Path $setting) -and (Get-Content $setting) -eq 'my setting')
    
    if ($Rerun) {
        $null = Install-WaveLink 'Run again' $NewInstaller '3.5.0.5259'
        Check 'settings survive running it again' ((Test-Path $setting) -and (Get-Content $setting) -eq 'my setting')
    }
}

if ($Script -like '*.exe') {
    Check 'the app leaves no temporary files' (-not (Test-Path (Join-Path $env:TEMP 'wavelink_app_*')))
}

if ($failed) { throw "$($failed.Count) checks failed" }
Write-Host "`nAll checks passed"
exit 0
