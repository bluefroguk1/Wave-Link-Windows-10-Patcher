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
    
    # Save user's error preference and set the script to stop on error (preference restored at end/fail)
    $OldErrorAction = $ErrorActionPreference
    $ErrorActionPreference = 'Stop'
    
    # Save the user's progress display preference (preference restored at end/fail)
    $OldProgressPreference = $ProgressPreference
    $ProgressPreference = 'SilentlyContinue'
    
    
    # Init variables for later
    $oldPackage = $null
    $tempDir = $null
    $restartNeeded = $false
    
    # Settings backups live outside the temp folder so a failed run can never lose them
    $backupRoot = Join-Path $env:LOCALAPPDATA 'WaveLinkPatcher'
    $backupSettingsDir = Join-Path $backupRoot 'settings_backup'
    

    try {
        # Verify a param is given
        if ([string]::IsNullOrWhiteSpace($Path)) {
            Show-Usage
            return
        }

        # Make sure the file exists
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
            Write-Host "`n[ERROR] The file '$Path' does not exist or is invalid." -ForegroundColor Red
            Show-Usage
            return
        }
        
        # Resolve the path so it's properly passed to the elevated powershell and the SDK tools
        $Path = (Resolve-Path -LiteralPath $Path -ErrorAction Stop).ProviderPath
        
        # The patched manifest targets Windows 10 2004 or newer
        $windowsVersion = [Environment]::OSVersion.Version
        if ($windowsVersion -lt [version]'10.0.19041.0') {
            throw "Windows 10 version 2004 (build 19041) or newer is required. This PC is on build $($windowsVersion.Build)."
        }
        
        # Make sure this is ran as an administrator
        if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
            # Print the error message and await user input
            Write-Host "[ERROR] PowerShell needs to be run as an Administrator. Please accept the UAC prompt." -ForegroundColor Red
            $null = Read-Host "Press Enter to continue and open the administrator prompt"
            
            # Pop up the UAC prompt and make sure they accepted
            try {
                $escScriptPath = $PSCommandPath.Replace("'", "''")
                $escInstallPath = $Path.Replace("'", "''")
                
                Start-Process -FilePath "powershell.exe" -ArgumentList "-NoExit -NoProfile -ExecutionPolicy Bypass -Command ""& '$escScriptPath' '$escInstallPath'""" -Verb RunAs
            } catch {
                Write-Host "`n[ERROR] Could not start an Administrator PowerShell: $_" -ForegroundColor Red
            }
            
            # A new admin powershell is either ran or not -- exit out
            return
        }
        
        # Packages install per user, so an admin prompt using another account would install for that account instead
        Assert-SameUserAsDesktop
        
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
        
        # Read the dependency versions this installer needs, and stop now if there are any we can't provide
        $dependencies = Get-ManifestDependencies $manifest
        $unknown = @($dependencies.Keys | Where-Object { $_ -notin @('Microsoft.VCLibs.140.00.UWPDesktop', 'Microsoft.WindowsAppRuntime.2') })
        if ($unknown.Count -gt 0) {
            throw "This Wave Link version needs dependencies the patcher does not support yet: $($unknown -join ', ')"
        }
        
        # Get the version number we are trying to install
        $newVersion = [version]$identity.GetAttribute('Version')
        
        Write-Host "Detected installer version: $newVersion" -ForegroundColor Yellow
        
        Write-Host "Checking for previously installed Wave Link installations..."

        # If more than one Wave Link Package is installed
        $installed = @(Get-AppxPackage -Name 'Elgato.WaveLink' -ErrorAction Stop)
        if ($installed.Count -gt 1) {
            throw "More than one Wave Link package is installed. You need to remove the old versions. This patcher only handles single installs."
        }

        # If only one Wave Link install is found
        if ($installed.Count -eq 1) {
            $oldPackage = $installed[0]

            Write-Host "Detected Wave Link Version: $($oldPackage.Version) ($($oldPackage.PackageFamilyName))" -ForegroundColor Yellow
            
            # Version checking
            if ([version]$oldPackage.Version -gt $newVersion) {
                throw "The version you have installed is newer than the one you are trying to install"
            }
        }
        
        # Same version already installed: a previous run may have stopped after this point, so finish the remaining steps
        $alreadyInstalled = $oldPackage -and [version]$oldPackage.Version -eq $newVersion
        if ($alreadyInstalled) {
            Write-Host "This version is already installed. Checking the remaining setup steps..." -ForegroundColor Yellow
        }
            
        # Close down problem programs
        Write-Host "Checking for problem programs to close..."
        CloseProblemPrograms
        
        # Check for Microsoft VCLibs installation
        $vclibName = 'Microsoft.VCLibs.140.00.UWPDesktop'
        $vclibMin = $dependencies[$vclibName]
        $vclibPackage = Get-InstalledDependency $vclibName $vclibMin
        
        # Install Microsoft VCLibs if needed and not found
        if (-not $vclibMin) {
            Write-Host "Microsoft VCLibs is not needed by this version"
        } elseif ($vclibPackage) {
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
            
        # Install Windows App Runtime if needed and not found
        if (-not $runtimeMin) {
            Write-Host "Windows App Runtime 2 is not needed by this version"
        } elseif ($appRuntime) {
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
        
        if (-not $alreadyInstalled) {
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
        
        if (-not $alreadyInstalled) {
            $cert = $null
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
                
                # An older patched install has the same publisher, so Windows updates it in place and keeps its settings.
                # Any other install has to be removed first.
                if ($oldPackage -and $oldPackage.Publisher -ne 'CN=WaveLinkPatched') {
                    Backup-Settings -PackageFamilyName $oldPackage.PackageFamilyName -BackupRoot $backupRoot -Destination $backupSettingsDir
                    
                    Write-Host "Removing old Wave Link installation..."
                    Remove-AppxPackage -Package $oldPackage.PackageFullName -ErrorAction Stop
                    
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
                if ($cert) {
                    Write-Host "Removing the imported certs..."
                    Remove-Item -Path "Cert:\CurrentUser\My\$($cert.Thumbprint)" -DeleteKey -Force -ErrorAction Continue
                    
                    $trustedCert = "Cert:\LocalMachine\TrustedPeople\$($cert.Thumbprint)"
                    if (Test-Path $trustedCert) {
                        Remove-Item -Path $trustedCert -Force -ErrorAction Continue
                    }
                }
            }
        }
        
        # Check for successful installation
        $newPackage = Get-AppxPackage -Name 'Elgato.WaveLink' -ErrorAction stop
        if (-not $newPackage -or [version]$newPackage.Version -ne $newVersion) {
            throw "New version installation failed."
        }
        
        # Restore backed up settings, including any left behind by an earlier run that failed
        if (Test-Path -LiteralPath $backupSettingsDir) {
            Write-Host "Restoring backed up settings files..."
            
            $newSettingsDir = Join-Path $env:LOCALAPPDATA ('Packages\' + $newPackage.PackageFamilyName)
            
            foreach ($folder in Get-ChildItem -LiteralPath $backupSettingsDir -Directory) {
                Copy-Folder -Source $folder.FullName -Destination (Join-Path $newSettingsDir $folder.Name)
            }
            
            Remove-Item -LiteralPath $backupSettingsDir -Recurse -Force
        }
        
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
            
            $restartNeeded = $driverInstall.ExitCode -eq 3010
            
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
        
        if ($restartNeeded) {
            Write-Host "`nInstallation complete! Restart Windows to finish installing the audio driver, then open Wave Link." -ForegroundColor Green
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
        
        if (Test-Path -LiteralPath $backupSettingsDir) {
            Write-Host "`nYour settings are safe in: $backupSettingsDir`nThey will be restored the next time this script succeeds." -ForegroundColor Yellow
        }
        
        # If temp files exist, prompt use for deletion
        if ($tempDir -and (Test-Path -LiteralPath $tempDir)) {
            Write-Host "`nTemporary files folder: $tempDir" -ForegroundColor Yellow
            
            $answer = Read-Host "Delete the temporary folder and all files inside it?`nType YES to delete or press enter to keep them"
            if ($answer.Trim() -ieq 'YES') {
                try {
                    Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction stop
                    Write-Host "Temporary files deleted"
                } catch {
                    Write-Host "Could not delete the temporary files: $_" -ForegroundColor Yellow
                }
            } else {
                Write-Host "Temporary files were not deleted"
            }
        }
    } finally {
        # Restore the user's old error and progress display preferences
        $ErrorActionPreference = $OldErrorAction
        $ProgressPreference = $OldProgressPreference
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

function Set-DataFolderLink {
    param([string]$LinkPath, [string]$TargetPath)
    
    $existing = Get-Item -LiteralPath $LinkPath -Force -ErrorAction SilentlyContinue
    if ($existing) {
        if ($existing.LinkType -eq 'Junction' -and $existing.Target -contains $TargetPath) {
            Write-Host "The directory junction already exists"
            return
        }
        
        # Left over from another install. Rename it instead of deleting, it may hold old settings.
        $renamed = "${LinkPath}_old_$(Get-Date -Format 'yyyyMMdd_HHmmss')"
        [System.IO.Directory]::Move($LinkPath, $renamed)
        Write-Host "Renamed an old Wave Link data folder to: $renamed" -ForegroundColor Yellow
    }
    
    New-Item -ItemType Junction -Path $LinkPath -Target $TargetPath -ErrorAction Stop | Out-Null
}

function Find-WinSDKFolder {
    $rawArch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
    $arch = switch ($rawArch.ToLower()) {
        "amd64"   { "x64" }
        "arm64"   { "arm64" }
        "x86"     { "x86" }
        default   { $null }
    }
    
    if (-not $arch) {
        Write-Host "ERROR: Could not detect hardware architecture" -ForegroundColor Red
        return $null
    }

    $roots = @("C:\Program Files (x86)\Windows Kits\10\bin", "C:\Program Files\Windows Kits\10\bin")
    $foundFiles = foreach ($r in $roots) {
        if (Test-Path $r) {
            Get-ChildItem $r -Recurse -Filter 'makeappx.exe' -ErrorAction SilentlyContinue | 
                Where-Object {
                    $_.DirectoryName -match "\\\d+(\.\d+){3}\\$arch$" -and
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
