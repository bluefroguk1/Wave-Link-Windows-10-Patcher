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
    $status = (& $find '^(Done|Not installed)' 10).Text
    $details = [AppControl]::All($app.MainWindowHandle) | Sort-Object { $_.Text.Length } -Descending | Select-Object -First 1
    [AppControl]::SavePicture($app.MainWindowHandle, (Join-Path (Split-Path $Script) "$Picture.png"))
    
    (& $find '^Close$' 11).Click()
    if (-not $app.WaitForExit(30000)) { $app.Kill(); throw 'The app did not close' }
    return [pscustomobject]@{ ExitCode = $app.ExitCode; Status = $status; Details = $details.Text }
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
