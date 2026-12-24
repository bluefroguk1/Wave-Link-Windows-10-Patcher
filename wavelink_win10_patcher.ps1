#Requires -Version 5.1
#Requires -PSEdition Desktop

<#
.SYNOPSIS
    Patches and installs the Elgato Wave Link v3 installer on Windows 10 systems.
.DESCRIPTION
    This script extracts the Wave Link installer, patches out the Windows 11 requirement, 
    repacks the installer, checks for required dependencies and drivers, installs everything
    for you, and deletes the created temporary files. It can also handle updating between
    versions and will restore settings upon doing so.
.PARAMETER FilePath
    The path to the target Wave Link .msix installer file.
.EXAMPLE
    .\wavelink_win10_patcher.ps1 "C:\Users\bl4nk\Desktop\Elgato.WaveLink_3.3.0.4529_x64.msix"
#>

# Define script usage params
param (
    [string]$FilePath
)

function Main {
    # Define the first param as a string
    param([string]$Path)
    
    # Stop on errors and hide progress bars. Both only apply inside this function.
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'
    
    # Init variables for later
    $oldPackage = $null
    $tempDir = $null
    $lock = $null
    $restartNeeded = $false
    
    # The app reads this: 1 = nothing changed for the user, 2 = Wave Link is installed but the setup is not finished,
    # 3 = the old Wave Link was removed and the new one is not installed
    $failureCode = 1
    
    # Settings backups live outside the temp folder so a failed run can never lose them
    $backupRoot = Join-Path $env:LOCALAPPDATA 'WaveLinkPatcher'
    $backupSettingsDir = Join-Path $backupRoot 'settings_backup'
    

    try {
        # Verify a param is given
        if ([string]::IsNullOrWhiteSpace($Path)) {
            Show-Usage
            exit 1
        }

        # Make sure the file exists
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
            Write-Host "`n[ERROR] The file '$Path' does not exist or is invalid." -ForegroundColor Red
            Show-Usage
            exit 1
        }
        
        # Resolve the path so it's properly passed to the elevated powershell and the SDK tools
        $Path = (Resolve-Path -LiteralPath $Path -ErrorAction Stop).ProviderPath
        
        # The patched manifest targets Windows 10 2004 or newer
        $windowsVersion = [Environment]::OSVersion.Version
        if ($windowsVersion -lt [version]'10.0.19041.0') {
            throw "Windows 10 version 2004 (build 19041) or newer is required. This PC is on build $($windowsVersion.Build)."
        }
        if ($windowsVersion -ge [version]'10.0.22000.0') {
            throw "This PC runs Windows 11, which does not need this patcher. Use Elgato's own Wave Link installer instead."
        }
        
        # Wave Link for Windows 10 is x64 only (the second variable is set when a 32-bit PowerShell is used)
        if ('AMD64' -notin @($env:PROCESSOR_ARCHITECTURE, $env:PROCESSOR_ARCHITEW6432)) {
            throw "This patcher only works on 64-bit Intel or AMD PCs."
        }
        
        # Make sure this is ran as an administrator
        if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
            # Print the error message and await user input
            Write-Host "[ERROR] PowerShell needs to be run as an Administrator. Please accept the UAC prompt." -ForegroundColor Red
            $null = Read-Host "Press Enter to continue and open the administrator prompt"
            
            # Pop up the UAC prompt and make sure they accepted
            try {
                Start-Process -FilePath "powershell.exe" -ArgumentList "-NoExit -NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" `"$Path`"" -Verb RunAs
            } catch {
                Write-Host "`n[ERROR] Could not start an Administrator PowerShell: $_" -ForegroundColor Red
                exit 1
            }
            
            # The new admin powershell takes over from here
            return
        }
        
        # Packages install per user, so an admin prompt using another account would install for that account instead
        Assert-SameUserAsDesktop
        
        # Two runs at once would remove each other's certificate halfway through an install
        $isFirst = $false
        $lock = [System.Threading.Mutex]::new($true, 'Global\WaveLinkPatcher', [ref]$isFirst)
        if (-not $isFirst) {
            throw "The patcher is already running in another window. Wait until that one has finished."
        }
        
        # The patched copy gets signed as trusted, so only accept an untouched installer from Elgato
        Write-Host "Checking the installer's signature..."
        Assert-Signature -Path $Path -Name 'the Wave Link installer' -Signer 'Corsair Memory, Inc.'
        
        # An earlier run that failed, or an older version of this script, may have left its certificate trusted
        Remove-PatcherCertificates
        
        # Create a temporary folder
        $tempDir = Join-Path $env:TEMP ("wavelink_patcher_" + [guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Force -Path $tempDir | Out-Null
        
        Write-Host "Using temporary folder: $tempDir" -ForegroundColor Yellow
        
        # Detect the Windows SDK
        Write-Host "Detecting newest Windows SDK folder..."
        $winsdk = Find-WinSDKFolder
        
        # Windows SDK not found, attempt installation
        if ($winsdk) {
            Write-Host "Found Windows SDK folder: $winsdk" -ForegroundColor Yellow
        } else {
            # URL and paths used
            $sdkUrl = 'https://go.microsoft.com/fwlink/?linkid=2382519'
            $sdkInstaller = Join-Path $tempDir 'winsdksetup.exe'
            $sdkLog = Join-Path $tempDir 'winsdk-install.log'
            
            Write-Host "Windows SDK is required and not found" -ForegroundColor Red
            Write-Host "Downloading and installing it now. This may take a few minutes..." -ForegroundColor Yellow
            
            # Download the installer
            Invoke-WebRequest `
                -Uri $sdkUrl `
                -Outfile $sdkInstaller `
                -UseBasicParsing `
                -ErrorAction stop
            
            Assert-Signature -Path $sdkInstaller -Name 'the Windows SDK download' -Signer 'Microsoft Corporation'
            
            # Run the installer
            $success = Start-Process `
                -FilePath $sdkInstaller `
                -ArgumentList "/quiet /norestart /log `"$sdkLog`"" `
                -Wait `
                -PassThru `
                -ErrorAction stop
                
            # Install failed (3010 means success, but a restart is needed)
            if ($success.ExitCode -notin @(0, 3010)) {
                throw "Windows SDK installation failed with exit code $($success.ExitCode). Check the log at: $sdkLog"
            }
            
            if ($success.ExitCode -eq 3010) { $restartNeeded = $true }
            
            # Double check the install was successful
            $winsdk = Find-WinSDKFolder
            if (-not $winsdk) {
                throw "Windows SDK setup finished but MakeAppx and/or SignTool were not found. Check the log at: $sdkLog"
            }
            
            Write-Host "Windows SDK was installed successfully" -ForegroundColor Green
        }
        
        # Set up MakeAppx and SignTool
        $makeappx = Join-Path $winsdk 'makeappx.exe'
        $signtool = Join-Path $winsdk 'signtool.exe'
        
        # Extract the installer files
        Write-Host "Unpacking the installer..."
        
        $msixDir = Join-Path $tempDir "msix"
        New-Item -ItemType Directory -Force -Path $msixDir | Out-Null
        
        Invoke-Tool -FilePath $makeappx -Arguments @('unpack', '/p', $Path, '/d', $msixDir, '/o') -FailMessage "Failed to unpack MSIX installer"
        
        # Locate the AppxManifest.xml
        $appmanifest = Join-Path $msixDir "AppxManifest.xml"
        if (-not (Test-Path $appmanifest)) {
            throw "AppxManifest.xml not found after unpack"
        }
        
        # Parse the xml
        $xml = [System.IO.File]::ReadAllText($appmanifest, [System.Text.Encoding]::UTF8)
        
        # Check that the installer is for Wave Link
        [xml]$manifest = $xml
        $identity = $manifest.DocumentElement.SelectSingleNode("*[local-name()='Identity']")
        
        if ($identity -eq $null) {
            throw "The installer manifest does not have an Identity element"
        }
        
        if ($identity.GetAttribute("Name") -ne 'Elgato.WaveLink') {
            throw "The MSIX installer you provided is not for Wave Link"
        }
        
        # The dependencies and driver below are all x64
        if ($identity.GetAttribute('ProcessorArchitecture') -ne 'x64') {
            throw "This patcher needs the x64 Wave Link installer, but you provided the $($identity.GetAttribute('ProcessorArchitecture')) one"
        }
        
        # Read the dependency versions this installer needs, and stop now if any are missing that we can't provide
        $dependencies = Get-ManifestDependencies $manifest
        $missing = @(Get-UnavailableDependencies $dependencies)
        if ($missing.Count -gt 0) {
            throw "This Wave Link version needs Microsoft packages that this patcher cannot install: $($missing -join ', '). Look for a newer version of the patcher, or use an older Wave Link."
        }
        
        # Get the version number we are trying to install
        $newVersion = [version]$identity.GetAttribute('Version')
        
        Write-Host "Detected installer version: $newVersion" -ForegroundColor Yellow
        
        Write-Host "Checking for previously installed Wave Link installations..."

        $installed = @(Get-AppxPackage -Name 'Elgato.WaveLink' -ErrorAction Stop)
        foreach ($package in $installed) {
            Write-Host "Detected Wave Link Version: $($package.Version) ($($package.PackageFamilyName))" -ForegroundColor Yellow
        }
        
        $action = Get-InstallAction $installed $newVersion
        $oldPackage = $installed | Select-Object -First 1
        
        if ($action -eq 'Finish') {
            $failureCode = 2
            Write-Host "This version is already installed. Checking the remaining setup steps..." -ForegroundColor Yellow
        }
        
        # Close down problem programs
        Write-Host "Checking for problem programs to close..."
        CloseProblemPrograms
        
        # Check for Microsoft VCLibs installation
        $vclibName = 'Microsoft.VCLibs.140.00.UWPDesktop'
        $vclibMin = $dependencies[$vclibName]
        $vclibPackage = Get-InstalledDependency $vclibName $vclibMin
        
        # Install Microsoft VCLibs if not found
        if ($vclibPackage) {
            Write-Host "Detected Microsoft VCLibs $($vclibPackage.Version) ($($vclibPackage.Architecture))" -ForegroundColor Yellow
        } else {
            Write-Host "Microsoft VCLibs $vclibMin (X64) or newer is required." -ForegroundColor Red
            Write-Host "Downloading and installing it now. This may take a few minutes..." -ForegroundColor Yellow
            
            # Set up URL and temp path
            $vcLibZip = Join-Path $tempDir "VCLibs.zip"
            $downloadUrl = "https://github.com/microsoft/winget-cli/releases/download/v1.9.25180/DesktopAppInstaller_Dependencies.zip"
            
            # Download VCLib installer
            Invoke-WebRequest -Uri $downloadUrl -OutFile $vcLibZip -UseBasicParsing -ErrorAction Stop
            
            # Extract VCLib files into a new folder
            $vcLibFolder = Join-Path $tempDir "vcLib"
            New-Item -ItemType Directory -Path $vcLibFolder -Force | Out-Null
            
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            [System.IO.Compression.ZipFile]::ExtractToDirectory(
                $vcLibZip,
                $vcLibFolder
            )
            
            # Get VCLibs package path
            $vcLibsPath = Join-Path $vcLibFolder "x64\Microsoft.VCLibs.140.00.UWPDesktop_14.0.33728.0_x64.appx"
            if (-not (Test-Path $vcLibsPath)) {
                throw "Required VCLibs package not found in download"
            }
            
            # Install VCLib
            Add-AppxPackage -Path $vcLibsPath -ForceApplicationShutdown -ErrorAction stop
            
            # Verify installation
            $vclibPackage = Get-InstalledDependency $vclibName $vclibMin
                
            if (-not $vclibPackage) {
                throw "Microsoft VCLibs installation verification failed"
            }
            
            Write-Host "Microsoft VCLibs $($vclibPackage.Version) (X64) installed successfully" -ForegroundColor Green
        }
        
        # Check for Windows App Runtime installation
        $runtimeName = 'Microsoft.WindowsAppRuntime.2'
        $runtimeMin = $dependencies[$runtimeName]
        $appRuntime = Get-InstalledDependency $runtimeName $runtimeMin
            
        # Install Windows App Runtime if not found
        if ($appRuntime) {
            Write-Host "Detected Windows App Runtime $($appRuntime.Version) ($($appRuntime.Architecture))" -ForegroundColor Yellow
        } else {
            Write-Host "Windows App Runtime $runtimeMin or newer is required." -ForegroundColor Red
            Write-Host "Downloading and installing it now. This may take a few minutes..." -ForegroundColor Yellow
            
            # URL and paths used
            $runtimeUrl = 'https://aka.ms/windowsappsdk/2.7/2.7.2/windowsappruntimeinstall-x64.exe'
            $runtimeInstaller = Join-Path $tempDir 'WindowsAppRuntimeInstall-x64.exe'
            
            # Download Windows App Runtime installer
            Invoke-WebRequest `
                -Uri $runtimeUrl `
                -Outfile $runtimeInstaller `
                -UseBasicParsing `
                -ErrorAction Stop
                
            Assert-Signature -Path $runtimeInstaller -Name 'the Windows App Runtime download' -Signer 'Microsoft Corporation'
            
            # Run the installer
            $success = Start-Process `
                -FilePath $runtimeInstaller `
                -ArgumentList '--quiet' `
                -WindowStyle Hidden `
                -Wait `
                -PassThru `
                -ErrorAction Stop
                
            # Check for successful installation
            if ($success.ExitCode -ne 0) {
                throw "Windows App Runtime installation failed with Exit Code $($success.ExitCode)"
            }
            
            # Verify the installation
            $runtimePackage = Get-InstalledDependency $runtimeName $runtimeMin
                
            if (-not $runtimePackage) {
                throw "Windows App Runtime installation verification failed"
            }
            
            Write-Host "Windows App Runtime $($runtimePackage.Version) ($($runtimePackage.Architecture)) installed successfully" -ForegroundColor Green
        }
        
        if ($action -ne 'Finish') {
            Write-Host "Patching the AppxManifest.xml..."
            
            # Lower the minimum Windows version and replace the publisher
            $xml = Edit-Manifest $xml
            
            # Save the modified AppxManifest.xml
            [System.IO.File]::WriteAllText($appmanifest, $xml, [System.Text.Encoding]::UTF8)
            
            # Repack the installer
            $patchedInstaller = Join-Path $tempDir "WaveLink_Installer_Patched.msix"
            Write-Host "Repacking the installer..."
            Invoke-Tool -FilePath $makeappx -Arguments @('pack', '/d', $msixDir, '/p', $patchedInstaller, '/o') -FailMessage "Failed to repack MSIX installer"
        }
        
        if ($oldPackage) {
            Write-Host "Closing any active Wave Link processes..."
            Stop-WaveLink $oldPackage
        }
        
        if ($action -ne 'Finish') {
            try {
                # Create a self-signed certificate
                Write-Host "Creating signing certificate..."
                $cert = New-SelfSignedCertificate -Type CodeSigningCert -Subject "CN=WaveLinkPatched" -KeyUsage DigitalSignature -FriendlyName "WaveLinkPatched" -CertStoreLocation "Cert:\CurrentUser\My"
                
                $certCer = Join-Path $tempDir "WaveLinkPatchedCert.cer"
                Export-Certificate -Cert $cert -FilePath $certCer | Out-Null
                
                # Sign straight from the certificate store so the private key is never written to disk
                Write-Host "Signing the patched installer with our new cert.."
                Invoke-Tool -FilePath $signtool -Arguments @('sign', '/fd', 'SHA256', '/sha1', $cert.Thumbprint, $patchedInstaller) -FailMessage "Failed to sign the patched installer"
                
                # Import the cert into the trusted store
                Write-Host "Importing the cert into TrustedPeople..."
                Import-Certificate -FilePath $certCer -CertStoreLocation "Cert:\LocalMachine\TrustedPeople" | Out-Null
                
                if ($action -eq 'Replace') {
                    Backup-Settings -PackageFamilyName $oldPackage.PackageFamilyName -BackupRoot $backupRoot -Destination $backupSettingsDir
                    
                    Write-Host "Removing old Wave Link installation..."
                    Remove-AppxPackage -Package $oldPackage.PackageFullName -ErrorAction Stop
                    $failureCode = 3
                    
                    # Check to make sure it was properly removed
                    if (Get-AppxPackage -Name 'Elgato.WaveLink' -ErrorAction Stop) {
                        throw "The old Wave Link package was not successfully removed."
                    }
                }
                
                # Install the patched msix file
                Write-Host "Installing the patched files..."
                Add-AppxPackage -Path $patchedInstaller -ForceApplicationShutdown -ErrorAction Stop
            } finally {
                # Never leave the certificate trusted, even if something above failed
                Write-Host "Removing the imported certs..."
                Remove-PatcherCertificates
            }
        }
        
        # Check for successful installation
        $newPackage = Get-AppxPackage -Name 'Elgato.WaveLink' -ErrorAction stop
        if (-not $newPackage -or [version]$newPackage.Version -ne $newVersion) {
            throw "New version installation failed."
        }
        $failureCode = 2
        
        # Restore backed up settings, including any left behind by an earlier run that failed
        $newSettingsDir = Join-Path $env:LOCALAPPDATA ('Packages\' + $newPackage.PackageFamilyName)
        Restore-Settings -BackupRoot $backupRoot -Source $backupSettingsDir -Destination $newSettingsDir -KeepNewer ($action -in @('Finish', 'Update'))
        
        Write-Host "Creating directory link to default Elgato Wave Link program data folder..."
        
        # Build paths for the directory junction
        $packagesDir = Join-Path $env:LOCALAPPDATA 'Packages'
        $linkPath = Join-Path $packagesDir 'Elgato.WaveLink_g54w8ztgkx496'
        $targetPath = Join-Path $packagesDir $newPackage.PackageFamilyName
        
        # Check to make sure the patched install has a data folder
        if (-not (Test-Path -LiteralPath $targetPath -PathType Container)) {
            throw "Patched Wave Link data folder not found: $targetPath"
        }
        
        if ($linkPath -eq $targetPath) {
            Write-Host "Wave Link already using the default program data folder"
        } else {
            Set-DataFolderLink -LinkPath $linkPath -TargetPath $targetPath
        }
        
        # Check for Elgato Audio Driver
        Write-Host "Checking for an installed Elgato Audio Driver..."
        $audioDriver = Get-CimInstance Win32_PnPSignedDriver |
            Where-Object { $_.DeviceName -eq 'Elgato Virtual Audio' } |
            Sort-Object { [version]$_.DriverVersion } -Descending |
            Select-Object -First 1
            
        # If the driver is not found, download and install it
        if ($audioDriver) {
            Write-Host "Detected Elgato Audio Driver: $($audioDriver.DriverVersion)"
            Write-Host "If Wave Link has no sound, uninstall 'Elgato Wave Link Driver' in Windows Settings, restart, and run this again to get the newest driver."
        } else {
            Write-Host "Elgato Audio Driver not found." -ForegroundColor Red
            Write-Host "Downloading and installing it now. This may take a few minutes..." -ForegroundColor Yellow
            
            # Get the URL to the latest driver from Elgato
            $driverUrl = (
                'https://gc-updates.elgato.com/windows/ewlw-update/final/device-update-check.php' +
                '?osName=Windows' +
                '&osVersion=10.0.22000.0' +
                '&osPlatform=x86_64' +
                "&appVersion=$newVersion" +
                '&appPlatform=x86_64' +
                '&appLanguage=en-US'
            )
            
            # Get the list of driver updates
            $driverUpdates = Invoke-RestMethod -Uri $driverUrl -ErrorAction Stop
            
            # Choose the newest driver
            $latestDriver = Select-Driver $driverUpdates
                
            # Check if driver url was found
            if (-not $latestDriver -or -not $latestDriver.downloadUrl) {
                throw "Elgato did not return a Wave Link Audio Driver download"
            }
            
            # Set up URL and paths
            $driverVersion = [version]$latestDriver.version
            $driverUrl = [string]$latestDriver.downloadUrl
            
            $driverInstaller = Join-Path $tempDir "WaveLinkDriver_$($driverVersion)_x64.msi"
            $driverLog = Join-Path $tempDir "wavelink-driver-install.log"
            
            # Download the driver
            Invoke-WebRequest `
                -Uri $driverUrl `
                -OutFile $driverInstaller `
                -UseBasicParsing `
                -ErrorAction stop
                
            Assert-Signature -Path $driverInstaller -Name 'the audio driver download' -Signer 'Corsair Memory, Inc.'
            
            # Install the driver
            $driverInstall = Start-Process `
                -FilePath "$env:SystemRoot\System32\msiexec.exe" `
                -ArgumentList "/i `"$driverInstaller`" /qn /norestart /L*v `"$driverLog`"" `
                -Wait `
                -PassThru `
                -ErrorAction Stop
                
            # Verify the installation was a success
            if ($driverInstall.ExitCode -notin @(0, 3010)) {
                throw "Elgato Wave Link Driver installation failed with Exit Code $($driverInstall.ExitCode). Check the log at: $driverLog"
            }
            
            if ($driverInstall.ExitCode -eq 3010) { $restartNeeded = $true }
            
            # Verify the driver was installed successfully
            $uninstallPaths = @(
                'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
                'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
            )

            $installedDriver = Get-ItemProperty -Path $uninstallPaths -ErrorAction SilentlyContinue |
                Where-Object { $_.DisplayName -eq 'Elgato Wave Link Driver' } |
                Sort-Object { [version]$_.DisplayVersion } -Descending |
                Select-Object -First 1

            if (-not $installedDriver -or [version]$installedDriver.DisplayVersion -lt $driverVersion) {
                throw "Elgato Wave Link Driver installation verification failed. Check the log at: $driverLog"
            }
            
            Write-Host "Elgato Wave Link Driver $($installedDriver.DisplayVersion) successfully installed" -ForegroundColor Green
        }
        
        # Remove the temporary files
        Write-Host "Removing the temporary files..."
        Remove-Item -Path $tempDir -Recurse -Force
        
        # Only mention these: a failed run of the original script keeps its settings backup in there
        $oldTempDirs = @(Get-ChildItem -LiteralPath $env:TEMP -Directory -Filter 'wavelink_patcher_*' -ErrorAction SilentlyContinue)
        if ($oldTempDirs.Count -gt 0) {
            Write-Host "`nEarlier failed runs left these folders behind. They may hold a backup of your settings, so check before deleting them:" -ForegroundColor Yellow
            $oldTempDirs | ForEach-Object { Write-Host "  $($_.FullName)" -ForegroundColor Yellow }
        }
        
        if ($restartNeeded) {
            Write-Host "`nInstallation complete! Restart Windows to finish the setup, then open Wave Link." -ForegroundColor Green
            return
        }
        
        Write-Host "`nInstallation complete! Launching Wave Link..." -ForegroundColor Green
        
        # Attempt launching Wave Link
        try {
            $launchManifest = Get-AppxPackageManifest -Package $newPackage.PackageFullName -ErrorAction stop
            $application = $launchManifest.Package.Applications.Application |
                Where-Object { $_.Executable -like '*Elgato.WaveLink.exe' } |
                Select-Object -First 1
                
            if (-not $application) {
                throw "Could not find the Wave Link application ID"
            }
            
            $appId = "$($newPackage.PackageFamilyName)!$($application.Id)"
            
            Start-Process -FilePath 'explorer.exe' `
                -ArgumentList "shell:AppsFolder\$appId" `
                -ErrorAction Stop
        } catch {
            Write-Host "Wave Link was installed, but could not be launched automatically: $_" -ForegroundColor Yellow
        }
    } catch {
        Write-Host "`n[FATAL ERROR] Script execution halted: `n$_" -ForegroundColor Red
        
        if ($failureCode -eq 2) {
            Write-Host "`nWave Link is installed, but the setup did not finish. Run this again with the same file to finish it." -ForegroundColor Yellow
        } elseif ($failureCode -eq 3) {
            Write-Host "`nYour old Wave Link was removed, but the new one could not be installed. Run this again with the same file. If that keeps failing, you can install your old version again." -ForegroundColor Yellow
        }
        
        if (Test-Path -LiteralPath $backupSettingsDir) {
            Write-Host "`nYour settings are safe in: $backupSettingsDir`nThey will be restored the next time this script succeeds, unless Wave Link has saved newer ones by then." -ForegroundColor Yellow
        }
        
        # Keep only the small logs. The unpacked and repacked installers are about 600 MB.
        if ($tempDir -and (Test-Path -LiteralPath $tempDir)) {
            Get-ChildItem -LiteralPath $tempDir -Force |
                Where-Object { $_.Extension -ne '.log' } |
                Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
            
            if (Get-ChildItem -LiteralPath $tempDir -Force) {
                Write-Host "`nLog files are in: $tempDir" -ForegroundColor Yellow
            } else {
                Remove-Item -LiteralPath $tempDir -Force
            }
        }
        
        exit $failureCode
    } finally {
        # The window may stay open, so let go of the lock now instead of when it closes
        if ($lock) { $lock.Dispose() }
    }
}

function Show-Usage {
    $ScriptName = Split-Path -Leaf $PSCommandPath
    
    Write-Host "Usage:"
    Write-Host "  .\$ScriptName `"<path_to_file>`"" -ForegroundColor Yellow
    Write-Host "Example:"
    Write-Host "  .\$ScriptName `"C:\Elgato.WaveLink_3.3.0.4529_x64.msix`"" -ForegroundColor Cyan
}

# Stop if the elevated prompt belongs to a different account than the signed in desktop
function Assert-SameUserAsDesktop {
    $sessionId = (Get-Process -Id $PID).SessionId
    $explorer = Get-CimInstance Win32_Process -Filter "Name='explorer.exe' AND SessionId=$sessionId" | Select-Object -First 1
    if (-not $explorer) { return }
    
    $desktopSid = (Invoke-CimMethod -InputObject $explorer -MethodName GetOwnerSid).Sid
    $currentSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    
    if ($desktopSid -and $desktopSid -ne $currentSid) {
        throw "The Administrator prompt is using a different account than the one signed in to Windows. Wave Link would be installed for the wrong user. Sign in with an administrator account, or temporarily make this account an administrator, and try again."
    }
}

# Stop unless the file is exactly as the expected company signed it
function Assert-Signature {
    param([string]$Path, [string]$Name, [string]$Signer)
    
    $signature = Get-AuthenticodeSignature -LiteralPath $Path
    if ($signature.Status -ne 'Valid') {
        throw "The signature of $Name is not valid ($($signature.Status)), so it may be damaged or changed. Try again with a new download."
    }
    
    $actual = $signature.SignerCertificate.GetNameInfo('SimpleName', $false)
    if ($actual -ne $Signer) {
        throw "The signature of $Name is from '$actual', not from $Signer. Try again with a new download."
    }
}

# Removes every certificate this patcher ever made, not only the one from this run
function Remove-PatcherCertificates {
    foreach ($store in @('Cert:\CurrentUser\My', 'Cert:\LocalMachine\TrustedPeople')) {
        Get-ChildItem -Path $store |
            Where-Object { $_.Subject -eq 'CN=WaveLinkPatched' } |
            ForEach-Object { Remove-Item -LiteralPath $_.PSPath -DeleteKey -Force -ErrorAction Continue }
    }
}

# Decides what to do about the Wave Link packages that are already installed
function Get-InstallAction {
    param([object[]]$Installed, [version]$NewVersion)
    
    if ($Installed.Count -eq 0) { return 'Install' }
    if ($Installed.Count -gt 1) {
        throw "More than one Wave Link package is installed. You need to remove the old versions. This patcher only handles single installs."
    }
    
    $oldVersion = [version]$Installed[0].Version
    if ($oldVersion -gt $NewVersion) {
        throw "The version you have installed is newer than the one you are trying to install"
    }
    
    # A previous run may have stopped after installing, so finish the remaining steps
    if ($oldVersion -eq $NewVersion) { return 'Finish' }
    
    # An older patched install has the same publisher, so Windows updates it in place and keeps its settings.
    # Any other install has to be removed first.
    if ($Installed[0].Publisher -eq 'CN=WaveLinkPatched') { return 'Update' }
    return 'Replace'
}

# Run an SDK tool quietly, but show what it said if it fails
function Invoke-Tool {
    param([string]$FilePath, [string[]]$Arguments, [string]$FailMessage)
    
    $output = & $FilePath @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "$FailMessage (exit code $LASTEXITCODE)`n$(($output | Select-Object -Last 15) -join "`n")"
    }
}

# Returns a table of dependency name -> minimum version
function Get-ManifestDependencies {
    param([xml]$Manifest)
    
    $result = @{}
    foreach ($node in $Manifest.DocumentElement.SelectNodes("*[local-name()='Dependencies']/*[local-name()='PackageDependency']")) {
        $result[$node.GetAttribute('Name')] = [version]$node.GetAttribute('MinVersion')
    }
    return $result
}

# Lists what is not installed and is newer than, or missing from, what this script can download
function Get-UnavailableDependencies {
    param([hashtable]$Needed)
    
    # Keep these the same as the downloads in Main
    $available = @{
        'Microsoft.VCLibs.140.00.UWPDesktop' = [version]'14.0.33728.0'
        'Microsoft.WindowsAppRuntime.2'      = [version]'2.7.2.0'
    }
    foreach ($name in $Needed.Keys) {
        $canInstall = $available.ContainsKey($name) -and $available[$name] -ge $Needed[$name]
        if (-not $canInstall -and -not (Get-InstalledDependency $name $Needed[$name])) {
            "$name $($Needed[$name])"
        }
    }
}

function Get-InstalledDependency {
    param([string]$Name, [version]$MinVersion)
    
    # Version is a string on package objects, so it has to be cast to compare correctly
    Get-AppxPackage -Name $Name -ErrorAction Stop |
        Where-Object {
            [version]$_.Version -ge $MinVersion -and
            $_.Architecture.ToString() -in @('X64', 'Neutral')
        } |
        Sort-Object { [version]$_.Version } -Descending |
        Select-Object -First 1
}

function Edit-Manifest {
    param([string]$Xml)
    
    # Replace the minimum required version
    $devicePattern = '(<TargetDeviceFamily\b[^>]*?\bMinVersion=")[^"]*(")'
    if ($Xml -notmatch $devicePattern) {
        throw "Failed to patch the minimum Windows version"
    }
    $Xml = [regex]::Replace($Xml, $devicePattern, '${1}10.0.19041.0${2}')
    
    # Replace the publisher
    $publisherPattern = '(<Identity\b[^>]*?\bPublisher=")[^"]*(")'
    if ($Xml -notmatch $publisherPattern) {
        throw "Failed to patch the publisher"
    }
    return [regex]::Replace($Xml, $publisherPattern, '${1}CN=WaveLinkPatched${2}')
}

function Select-Driver {
    param($Updates)
    
    # Wave Link itself uses the first name. Elgato's list only has the second for some older versions.
    foreach ($name in @('Elgato Wave Link Driver', 'Elgato Wave Link Driver New Installations')) {
        $driver = $Updates.appDevices |
            Where-Object { $_.name -eq $name } |
            ForEach-Object { $_.drivers } |
            Sort-Object { [version]$_.version } -Descending |
            Select-Object -First 1
        if ($driver) { return $driver }
    }
}

function Stop-WaveLink {
    param($Package)
    
    $curSession = (Get-Process -Id $PID).SessionId
    $packagePath = ($Package.InstallLocation.TrimEnd('\') + '\')
    
    $processes = @(Get-Process -ErrorAction Stop | Where-Object {
        $_.SessionId -eq $curSession -and
        $_.Path -and
        $_.Path.StartsWith($packagePath, [StringComparison]::OrdinalIgnoreCase)
    })
    
    foreach ($process in $processes) {
        Stop-Process -Id $process.Id -Force -ErrorAction Stop
        Wait-Process -Id $process.Id -Timeout 10 -ErrorAction SilentlyContinue
    }
}

function Backup-Settings {
    param([string]$PackageFamilyName, [string]$BackupRoot, [string]$Destination)
    
    $source = Join-Path $env:LOCALAPPDATA ('Packages\' + $PackageFamilyName)
    if (-not (Test-Path -LiteralPath $source)) { return }
    
    # Never overwrite a backup that was not restored yet
    if (Test-Path -LiteralPath $Destination) {
        Move-Item -LiteralPath $Destination -Destination (Join-Path $BackupRoot ('unrestored_' + (Get-Date -Format 'yyyyMMdd_HHmmss')))
    }
    
    # Copy under another name first so an interrupted copy is never mistaken for a full backup
    $partial = "$Destination.partial"
    if (Test-Path -LiteralPath $partial) {
        Remove-Item -LiteralPath $partial -Recurse -Force
    }
    New-Item -ItemType Directory -Path $partial -Force | Out-Null
    
    Write-Host "Backing up old settings: '$source' -> '$Destination'" -ForegroundColor Yellow
    foreach ($folder in @('LocalCache', 'LocalState', 'RoamingState', 'Settings')) {
        $folderPath = Join-Path $source $folder
        if (Test-Path -LiteralPath $folderPath) {
            Copy-Folder -Source $folderPath -Destination (Join-Path $partial $folder)
        }
    }
    Move-Item -LiteralPath $partial -Destination $Destination
}

function Restore-Settings {
    param([string]$BackupRoot, [string]$Source, [string]$Destination, [bool]$KeepNewer)
    
    if (-not (Test-Path -LiteralPath $Source)) { return }
    
    if ($KeepNewer) {
        # Only files with real settings count. Wave Link writes a log each time it opens and starts with an empty '{}'
        # settings file, and Windows itself writes to 'Settings' during an install.
        $backupTime = (Get-Item -LiteralPath $Source).LastWriteTime
        $folders = @('LocalState', 'RoamingState') | ForEach-Object { Join-Path $Destination $_ }
        $newer = Get-ChildItem -LiteralPath $folders -Recurse -File -Force -ErrorAction SilentlyContinue |
            Where-Object {
                $_.LastWriteTime -gt $backupTime -and
                $_.Length -gt 2 -and
                $_.FullName -notmatch '\\LocalState\\Logs\\'
            } |
            Select-Object -First 1
        
        if ($newer) {
            $kept = Join-Path $BackupRoot ('unrestored_' + (Get-Date -Format 'yyyyMMdd_HHmmss'))
            Move-Item -LiteralPath $Source -Destination $kept
            Write-Host "Wave Link has newer settings than an old backup, so the backup was not restored. It is kept in: $kept" -ForegroundColor Yellow
            return
        }
    }
    
    Write-Host "Restoring backed up settings files..."
    foreach ($folder in Get-ChildItem -LiteralPath $Source -Directory) {
        Copy-Folder -Source $folder.FullName -Destination (Join-Path $Destination $folder.Name)
    }
    Remove-Item -LiteralPath $Source -Recurse -Force
}

function Set-DataFolderLink {
    param([string]$LinkPath, [string]$TargetPath)
    
    $existing = Get-Item -LiteralPath $LinkPath -Force -ErrorAction SilentlyContinue
    if ($existing) {
        if ($existing.LinkType -eq 'Junction') {
            # Only a link, so this never touches the files in the folder it points to
            [System.IO.Directory]::Delete($LinkPath)
        } else {
            # Left over from another install. Rename it instead of deleting, it may hold old settings.
            $renamed = "${LinkPath}_old_$(Get-Date -Format 'yyyyMMdd_HHmmss')"
            [System.IO.Directory]::Move($LinkPath, $renamed)
            Write-Host "Renamed an old Wave Link data folder to: $renamed" -ForegroundColor Yellow
        }
    }
    
    New-Item -ItemType Junction -Path $LinkPath -Target $TargetPath -ErrorAction Stop | Out-Null
}

function Find-WinSDKFolder {
    $roots = @("C:\Program Files (x86)\Windows Kits\10\bin", "C:\Program Files\Windows Kits\10\bin")
    $foundFiles = foreach ($r in $roots) {
        if (Test-Path $r) {
            Get-ChildItem $r -Recurse -Filter 'makeappx.exe' -ErrorAction SilentlyContinue | 
                Where-Object {
                    $_.DirectoryName -match "\\\d+(\.\d+){3}\\x64$" -and
                    (Test-Path (Join-Path $_.DirectoryName "signtool.exe"))
                }
        }
    }

    if ($foundFiles) {
        $newest = $foundFiles | Sort-Object { 
            [version]($_.Directory.Parent.Name) 
        } -Descending | Select-Object -First 1

        return $newest.DirectoryName
    }

    return $null
}

function CloseProblemPrograms {
    $problemProgs = @("AppInstaller", "WinStore.App")
    foreach ($process in $problemProgs) {
        $running = Get-Process -Name $process -ErrorAction SilentlyContinue
        if ($running) {
                Write-Host "Closing $process..."
                $running | Stop-Process -Force -ErrorAction SilentlyContinue
                $running | Wait-Process -Timeout 5 -ErrorAction SilentlyContinue

                if (Get-Process -Name $process -ErrorAction SilentlyContinue) {
                    Write-Host "[WARNING] $process is still running." -ForegroundColor Yellow
                }
        }
    }
}

function Copy-Folder {
    param([string]$Source, [string]$Destination)
    
    # Create the new folder
    New-Item -ItemType Directory -Path $Destination -Force | Out-Null
    
    # Copy files/folders using robocopy (returns 0-7 for success and 8+ for failure)
    & robocopy.exe $Source $Destination /E /COPY:DAT /DCOPY:DAT /R:1 /W:1 /XJ /NP /NFL /NDL /NJH /NJS | Out-Null
    
    # Check for errors
    if ($LASTEXITCODE -ge 8) {
        throw "Folder copy failed ($LASTEXITCODE): '$Source' -> '$Destination'"
    }   
}

Main -Path $FilePath
