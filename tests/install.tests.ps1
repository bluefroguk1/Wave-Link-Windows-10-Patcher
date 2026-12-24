# Really installs Wave Link, so only run this on a throwaway PC: patches in an older version, then updates it.
# $Script is the .ps1, or the app's .exe, which is then used through its window like a person would.
param(
    [Parameter(Mandatory)][string]$Script,
    [Parameter(Mandatory)][string]$OldInstaller,
    [Parameter(Mandatory)][string]$NewInstaller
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
    Add-Type -AssemblyName System.Drawing
    Add-Type -ReferencedAssemblies System.Drawing -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Runtime.InteropServices;
using System.Text;

public class AppControl
{
    public IntPtr Handle;
    public string Text;

    delegate bool Found(IntPtr handle, IntPtr unused);
    [DllImport("user32.dll")] static extern bool EnumChildWindows(IntPtr parent, Found found, IntPtr unused);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr SendMessage(IntPtr handle, int message, IntPtr size, StringBuilder text);
    [DllImport("user32.dll")] static extern bool PostMessage(IntPtr handle, int message, IntPtr a, IntPtr b);
    [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr handle, out Rectangle edges);

    public static AppControl[] All(IntPtr window)
    {
        var controls = new List<AppControl>();
        EnumChildWindows(window, (handle, unused) =>
        {
            var text = new StringBuilder(200000);
            SendMessage(handle, 0x000D /* WM_GETTEXT */, (IntPtr)text.Capacity, text);
            controls.Add(new AppControl { Handle = handle, Text = text.ToString().Replace("&", "") });
            return true;
        }, IntPtr.Zero);
        return controls.ToArray();
    }

    public void Click() { PostMessage(Handle, 0x00F5 /* BM_CLICK */, IntPtr.Zero, IntPtr.Zero); }

    public static void SavePicture(IntPtr window, string path)
    {
        Rectangle edges; // Windows fills this with left, top, right, bottom
        GetWindowRect(window, out edges);
        using (var picture = new Bitmap(edges.Width - edges.X, edges.Height - edges.Y))
        using (var graphics = Graphics.FromImage(picture))
        {
            graphics.CopyFromScreen(edges.X, edges.Y, 0, 0, picture.Size);
            picture.Save(path);
        }
    }
}
'@
    $app = Start-Process $Script -ArgumentList "`"$Installer`"" -PassThru
    $null = $app.Handle # without this, ExitCode stays empty
    $timer = [Diagnostics.Stopwatch]::StartNew()
    
    # Waits for a control by the text a person sees, for at most the given number of minutes
    $find = {
        param($Text, $Minutes)
        do {
            Start-Sleep -Milliseconds 500
            $app.Refresh()
            $controls = if ($app.MainWindowHandle -ne [IntPtr]::Zero) { [AppControl]::All($app.MainWindowHandle) }
            $control = $controls | Where-Object { $_.Text -match $Text } | Select-Object -First 1
            if ($control) { return $control }
        } until ($app.HasExited -or $timer.Elapsed.TotalMinutes -gt $Minutes)
        $seen = ($controls | ForEach-Object { $_.Text }) -join ' | '
        if (-not $app.HasExited) { $app.Kill() }
        throw "The app never showed '$Text'. It showed: $seen"
    }
    
    (& $find '^Install Wave Link$' 1).Click()
    $status = (& $find '^(Done|Not installed|Wave Link is installed, but|Your old)' 10).Text
    $details = & $find '^Wave Link Patcher \d' 11
    [AppControl]::SavePicture($app.MainWindowHandle, (Join-Path (Split-Path $Script) "$Picture.png"))
    
    (& $find '^Close$' 11).Click()
    if (-not $app.WaitForExit(30000)) { $app.Kill(); throw 'The app did not close' }
    return [pscustomobject]@{ ExitCode = $app.ExitCode; Status = $status; Details = $details.Text }
}

# Runs the script or the app. For the script, the status is simply everything it printed.
function Invoke-Patcher([string]$Step, [string]$Installer) {
    Write-Host "`n=== $Step ==="
    if ($Script -like '*.exe') {
        $result = Invoke-App $Installer $Step
    } else {
        $details = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $Script $Installer | Out-String
        $result = [pscustomobject]@{ ExitCode = $LASTEXITCODE; Status = $details; Details = $details }
    }
    Write-Host "$($result.Details)`nStatus: $($result.Status.Trim().Split("`n")[-1])"
    return $result
}

function Install-WaveLink([string]$Step, [string]$Installer, [string]$Version) {
    $result = Invoke-Patcher $Step $Installer
    $script:lastStatus = $result.Status
    Check "${Step}: the script finishes" ($result.ExitCode -eq 0 -and $result.Details -match 'Installation complete')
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

$Script = (Resolve-Path $Script).ProviderPath

$fake = Join-Path $env:TEMP "Kibble$([char]0x2019)s fake.msix"
Set-Content -LiteralPath $fake 'not a real installer'
$result = Invoke-Patcher 'Wrong file' $fake
Check 'a wrong file is refused with a reason' ($result.ExitCode -eq 1 -and $result.Status -match 'is not valid')

$isFirst = $false
$lock = [System.Threading.Mutex]::new($true, 'Global\WaveLinkPatcher', [ref]$isFirst)
$result = Invoke-Patcher 'Already running' $OldInstaller
$lock.Dispose()
Check 'a second copy is refused while one is running' ($isFirst -and $result.ExitCode -eq 1 -and $result.Status -match 'already running')

if ($Script -like '*.exe') {
    Check 'the details show the app version' ($result.Details -match '^Wave Link Patcher \d+\.\d+\.\d+')
} else {
    # Someone who tries again in the same window must not be told that it is still running
    $plain = Join-Path $env:TEMP 'fake.msix'
    Copy-Item -LiteralPath $fake $plain
    $output = & powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "& '$Script' '$plain'; & '$Script' '$plain'" | Out-String
    Write-Host "`n=== Twice in one window ===`n$output"
    Check 'a failed run lets go of its lock' (([regex]::Matches($output, 'is not valid')).Count -eq 2 -and $output -notmatch 'already running')
}

# The driver is the last download, so without it Wave Link gets installed but the setup fails. Only for the app,
# so that the script still shows a first install that works in one go.
if ($Script -like '*.exe') {
    $hosts = "$env:SystemRoot\System32\drivers\etc\hosts"
    $oldHosts = [IO.File]::ReadAllText($hosts)
    [IO.File]::AppendAllText($hosts, "`r`n0.0.0.0 edge.elgato.com`r`n0.0.0.0 gc-updates.elgato.com`r`n")
    $result = Invoke-Patcher 'No driver download' $OldInstaller
    [IO.File]::WriteAllText($hosts, $oldHosts)
    Clear-DnsClientCache
    Check 'the app says that only the setup is unfinished' ($result.ExitCode -eq 2 -and $result.Status -match '^Wave Link is installed, but' -and (Get-AppxPackage -Name 'Elgato.WaveLink'))
}

$package = Install-WaveLink 'Install 3.4' $OldInstaller '3.4.0.4650'
if ($package) {
    $setting = Join-Path $packages "$($package.PackageFamilyName)\LocalState\patcher_test.txt"
    Set-Content $setting 'my setting' -ErrorAction Continue
    
    $null = Install-WaveLink 'Update to 3.5' $NewInstaller '3.5.0.5259'
    Check 'settings survive the update' ((Test-Path $setting) -and (Get-Content $setting) -eq 'my setting')
    
    # A forgotten backup that is older than the settings in use
    $oldBackup = Join-Path $env:LOCALAPPDATA 'WaveLinkPatcher\settings_backup'
    New-Item -ItemType Directory -Path "$oldBackup\LocalState" -Force | Out-Null
    Set-Content "$oldBackup\LocalState\patcher_test.txt" 'old setting'
    (Get-Item $oldBackup).LastWriteTime = (Get-Date).AddDays(-1)
    $null = Install-WaveLink 'Run again' $NewInstaller '3.5.0.5259'
    Check 'settings survive running it again' ((Test-Path $setting) -and (Get-Content $setting) -eq 'my setting')
    Check 'it says that the old backup was kept' ($lastStatus -match 'newer settings')
    
    # Refused after unpacking, so this also shows that a late failure cleans up
    $result = Invoke-Patcher 'Downgrade' $OldInstaller
    Check 'a downgrade is refused and changes nothing' ($result.ExitCode -eq 1 -and $result.Status -match 'newer than' -and (Get-AppxPackage -Name 'Elgato.WaveLink').Version -eq '3.5.0.5259')
}

# Replace a copy from another patcher, and fail right after that copy is removed
if ($Script -like '*.ps1') {
    Write-Host "`n=== Prepare a copy from another patcher ==="
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Script, [ref]$null, [ref]$null)
    $ast.EndBlock.Statements |
        Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] } |
        ForEach-Object { . ([scriptblock]::Create($_.Extent.Text)) }
    
    $work = Join-Path $env:TEMP 'other_patcher'; $files = Join-Path $work 'files'; $other = Join-Path $work 'other.msix'; $cer = Join-Path $work 'other.cer'
    New-Item -ItemType Directory -Path $files | Out-Null
    $sdk = Find-WinSDKFolder
    Invoke-Tool "$sdk\makeappx.exe" @('unpack', '/p', $OldInstaller, '/d', $files, '/o') 'Unpack failed'
    $manifest = Join-Path $files 'AppxManifest.xml'
    [IO.File]::WriteAllText($manifest, (Edit-Manifest ([IO.File]::ReadAllText($manifest))).Replace('CN=WaveLinkPatched', 'CN=OtherPatcher'), [Text.Encoding]::UTF8)
    Invoke-Tool "$sdk\makeappx.exe" @('pack', '/d', $files, '/p', $other, '/o') 'Repack failed'
    $cert = New-SelfSignedCertificate -Type CodeSigningCert -Subject 'CN=OtherPatcher' -KeyUsage DigitalSignature -CertStoreLocation 'Cert:\CurrentUser\My'
    Invoke-Tool "$sdk\signtool.exe" @('sign', '/fd', 'SHA256', '/sha1', $cert.Thumbprint, $other) 'Signing failed'
    Export-Certificate -Cert $cert -FilePath $cer | Out-Null
    Import-Certificate -FilePath $cer -CertStoreLocation 'Cert:\LocalMachine\TrustedPeople' | Out-Null
    
    Stop-WaveLink (Get-AppxPackage -Name 'Elgato.WaveLink')
    Get-AppxPackage -Name 'Elgato.WaveLink' | Remove-AppxPackage
    Add-AppxPackage -Path $other
    $family = (Get-AppxPackage -Name 'Elgato.WaveLink').PackageFamilyName
    Set-Content (Join-Path $packages "$family\LocalState\patcher_test.txt") 'other setting'
    
    $line = 'Write-Host "Installing the patched files..."'
    $text = [IO.File]::ReadAllText($Script)
    if (-not $text.Contains($line)) { throw 'The line to fail at has changed' }
    $realScript = $Script
    $Script = Join-Path $work 'fails.ps1'
    [IO.File]::WriteAllText($Script, $text.Replace($line, "$line; throw 'TEST FAILURE'"))
    $result = Invoke-Patcher 'Fail after removing the old copy' $NewInstaller
    $Script = $realScript
    Check 'a failed replacement says what happened and how to recover' ($result.ExitCode -eq 3 -and $result.Status -match 'Your old Wave Link was removed' -and $result.Status -match 'settings are safe in')
    
    $package = Install-WaveLink 'Try again' $NewInstaller '3.5.0.5259'
    $setting = Join-Path $packages "$($package.PackageFamilyName)\LocalState\patcher_test.txt"
    Check 'the settings come back when trying again' ((Test-Path $setting) -and (Get-Content $setting) -eq 'other setting')
    Remove-Item $work -Recurse -Force
}
Check 'no temporary files are left behind' (-not (Test-Path (Join-Path $env:TEMP 'wavelink_*')))

if ($failed) { throw "$($failed.Count) checks failed" }
Write-Host "`nAll checks passed"
exit 0
