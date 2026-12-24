# Builds app\WaveLinkPatcher.exe with the C# compiler that comes with Windows, so nothing has to be installed.
$ErrorActionPreference = 'Stop'
$compiler = Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
$exe = Join-Path $PSScriptRoot 'WaveLinkPatcher.exe'
$script = Join-Path (Split-Path $PSScriptRoot) 'wavelink_win10_patcher.ps1'

& $compiler /nologo /target:winexe /optimize /warnaserror "/out:$exe" "/win32manifest:$PSScriptRoot\app.manifest" "/resource:$script,patcher.ps1" `
    /reference:System.dll /reference:System.Core.dll /reference:System.Drawing.dll /reference:System.Windows.Forms.dll "$PSScriptRoot\WaveLinkPatcher.cs"
if ($LASTEXITCODE -ne 0) { throw "The build failed with exit code $LASTEXITCODE" }
Write-Host "Built $exe"
