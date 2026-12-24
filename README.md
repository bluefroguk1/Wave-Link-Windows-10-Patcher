# Wave Link v3 Windows 10 Patcher

An automated PowerShell script to patch and install the Elgato Wave Link MSIX package on Windows 10 systems. The script unpacks the installer, patches out the Windows 11 requirement, checks for and installs required dependencies, and automatically cleans up temporary files after a successful installation. It can also handle updating between versions and will restore your settings upon doing so.

## Prerequisites

Before running the patcher, ensure you have the following:

1. **Wave Link Installer**: Download the latest official package from the [Elgato Downloads Page](https://www.elgato.com/us/en/s/downloads). The script checks Elgato's signature and refuses modified copies.
2. **64-bit Windows 10**, version 2004 or newer. Windows 11 is refused, as Elgato's own installer works there.
3. Previously the Windows SDK, Microsoft VCLibs, and Windows App Runtime were needed as well, but the script now handles installing them automatically.

---

## The Easy Way: the App

`WaveLinkPatcher.exe` is a small window around the same script, for 64-bit Windows 10.

**Not yet tested on real Windows 10.** Automatic tests install Wave Link with it on Windows Server 2022, which is close but not the same. Back up your Wave Link settings first.

1. Download `WaveLinkPatcher.exe` from the [latest release](https://github.com/bluefroguk1/Wave-Link-Windows-10-Patcher/releases/latest).
2. Double-click it and click **Yes** when Windows asks for permission. Use the Windows account you want Wave Link installed for.
3. Click **Choose file...** and pick the **x64** Wave Link `.msix` you downloaded from Elgato.
4. Click **Install Wave Link** and wait until it says **Done**.

The app is not signed, so Windows may show "Windows protected your PC". If you got it from this repository, click **More info**, then **Run anyway**.

If it fails, click **Copy details** and include them when you ask for help. To build the app yourself, run `.\app\build.ps1`; it uses the compiler that comes with Windows.

---

## Usage Instructions (Script)

1. Put `wavelink_win10_patcher.ps1` and the **x64** Wave Link `.msix` in the same folder.
2. Open the Start menu, search for **Windows PowerShell**, right-click it and choose **Run as administrator**. Use the same Windows account you want Wave Link installed for. PowerShell 7 is not supported.
3. Go to the folder and run the script with the name of your `.msix` file, changing both to match yours:

```powershell
cd "$env:USERPROFILE\Desktop"
Set-ExecutionPolicy -ExecutionPolicy Bypass -Scope Process
.\wavelink_win10_patcher.ps1 ".\Elgato.WaveLink_3.5.0.5259_x64.msix"
```

The script will automatically patch the installer, install the program, and delete the temporary files upon completion.

If it stops partway, fix the problem it reports and run the same command again. It picks up the remaining steps and restores any settings it backed up to `%LOCALAPPDATA%\WaveLinkPatcher`. If Wave Link has saved newer settings since then, the backup stays in that folder instead.

---

## Troubleshooting

### Execution Policy Error
If PowerShell returns an error stating that the script *“cannot be loaded because running scripts is disabled on this system”*, your current execution policy context is blocking third-party scripts.

To temporarily bypass this restriction for your **active PowerShell session only**, run this command:

```powershell
Set-ExecutionPolicy -ExecutionPolicy Bypass -Scope Process
```

Once executed, re-run the patcher script normally.

---

## Credits, Motivation, and Thanks

This script was inspired by [DRDRDRRDDRDR](https://github.com/DRDRDRRDDRDR). He made a whole program to handle everything, but I created this because I was having problems with his implementation, and I was looking for a simple script-based solution rather than a full application to handle the patch/installation process.

Thanks to BurdTird for pointing out problems with VCLib being required and helping test out how to get it fixed.

---

## Screenshots

![Elgato Wave Link Windows 10 Patcher example](https://github.com/user-attachments/assets/24f022d8-3fce-4b56-930f-60a10d5e5db6)

![Elgato Wave Link v3 running on Windows 10](https://github.com/user-attachments/assets/74926d82-8adf-4535-b6f1-9df11e71df4f)
