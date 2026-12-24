// A window around wavelink_win10_patcher.ps1, which is built into the exe. All the real work and checks are in the script.
// Built by build.ps1 with the C# 5 compiler that comes with Windows, so newer C# syntax does not work here.
using System;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading.Tasks;
using System.Windows.Forms;

[assembly: AssemblyTitle("Wave Link Patcher for Windows 10")]
[assembly: AssemblyProduct("Wave Link Patcher for Windows 10")]

// Raise both for every release
[assembly: AssemblyFileVersion("1.0.1.0")]
[assembly: AssemblyInformationalVersion("1.0.1")]

static class Program
{
    // An installer dropped onto the exe arrives as the first argument
    [STAThread]
    static int Main(string[] args)
    {
        Application.EnableVisualStyles();
        Application.SetCompatibleTextRenderingDefault(false);
        using (var window = new PatcherWindow(args.Length > 0 ? args[0] : ""))
        {
            Application.Run(window);
            return window.ExitCode;
        }
    }
}

class PatcherWindow : Form
{
    public int ExitCode = 1;

    bool running;
    readonly TextBox file = new TextBox { Name = "file", ReadOnly = true, Dock = DockStyle.Fill, AccessibleName = "Chosen installer" };
    readonly Button browse = new Button { Name = "browse", Text = "&Choose file...", AutoSize = true };
    readonly Button install = new Button { Name = "install", Text = "&Install Wave Link", AutoSize = true, Enabled = false };
    readonly ProgressBar progress = new ProgressBar { Name = "progress", Dock = DockStyle.Fill, Visible = false, Style = ProgressBarStyle.Marquee };
    readonly Label status = new Label { Name = "status", AutoSize = true, Dock = DockStyle.Fill, Text = "Choose the installer to begin." };
    readonly TextBox log = new TextBox { Name = "log", Multiline = true, ReadOnly = true, ScrollBars = ScrollBars.Vertical, Dock = DockStyle.Fill, MaxLength = 0, AccessibleName = "Details" };
    readonly Button copy = new Button { Name = "copy", Text = "Copy &details", AutoSize = true, Enabled = false };
    readonly Button close = new Button { Name = "close", Text = "Cl&ose", AutoSize = true };

    [DllImport("kernel32.dll")]
    static extern int GetOEMCP();

    public PatcherWindow(string path)
    {
        Text = "Wave Link Patcher for Windows 10";
        Font = SystemFonts.MessageBoxFont;
        AutoScaleDimensions = new SizeF(96, 96);
        AutoScaleMode = AutoScaleMode.Dpi;
        ClientSize = new Size(640, 460);
        MinimumSize = new Size(480, 380);
        StartPosition = FormStartPosition.CenterScreen;
        status.Font = new Font(Font, FontStyle.Bold);

        var intro = new Label
        {
            AutoSize = true,
            Dock = DockStyle.Fill,
            Text = "1. Download Wave Link for Windows (x64) .msix file from elgato.com/downloads.\n" +
                   "2. Choose the file you downloaded.\n" +
                   "3. Click Install Wave Link."
        };

        var buttons = new FlowLayoutPanel { AutoSize = true, Dock = DockStyle.Fill, FlowDirection = FlowDirection.RightToLeft };
        buttons.Controls.Add(close);
        buttons.Controls.Add(copy);

        var table = new TableLayoutPanel { Dock = DockStyle.Fill, ColumnCount = 2, RowCount = 7, Padding = new Padding(12) };
        table.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        table.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        for (int row = 0; row < 7; row++)
        {
            table.RowStyles.Add(row == 5 ? new RowStyle(SizeType.Percent, 100) : new RowStyle(SizeType.AutoSize));
        }
        table.Controls.Add(intro, 0, 0);
        table.Controls.Add(file, 0, 1);
        table.Controls.Add(browse, 1, 1);
        table.Controls.Add(install, 0, 2);
        table.Controls.Add(status, 0, 3);
        table.Controls.Add(progress, 0, 4);
        table.Controls.Add(log, 0, 5);
        table.Controls.Add(buttons, 0, 6);
        foreach (Control wide in new Control[] { intro, install, status, progress, log, buttons })
        {
            table.SetColumnSpan(wide, 2);
            wide.Margin = new Padding(3, 6, 3, 6);
        }
        Controls.Add(table);

        browse.Click += delegate { Browse(); };
        install.Click += Install;
        copy.Click += delegate { CopyDetails(); };
        close.Click += delegate { Close(); };
        FormClosing += OnClosing;

        if (path != "") Choose(path);
    }

    void Browse()
    {
        using (var dialog = new OpenFileDialog())
        {
            dialog.Title = "Choose the Wave Link installer";
            dialog.Filter = "Wave Link installer (*.msix)|*.msix";
            dialog.InitialDirectory = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Downloads");
            if (dialog.ShowDialog(this) == DialogResult.OK) Choose(dialog.FileName);
        }
    }

    void Choose(string path)
    {
        file.Text = path;
        install.Enabled = path.EndsWith(".msix", StringComparison.OrdinalIgnoreCase);
        status.ForeColor = SystemColors.ControlText;
        status.Text = install.Enabled ? "Ready to install." : "That is not a Wave Link installer. Choose a file ending in .msix.";
    }

    async void Install(object sender, EventArgs e)
    {
        SetRunning(true);
        log.Clear();
        AddLine("Wave Link Patcher " + Application.ProductVersion);
        status.ForeColor = SystemColors.ControlText;
        status.Text = "Installing. This can take several minutes. Please leave this window open.";

        string path = file.Text;
        try
        {
            ExitCode = await Task.Run(() => RunScript(path));
        }
        catch (Exception error)
        {
            ExitCode = 1;
            AddLine("[FATAL ERROR] The patcher could not run:");
            AddLine(error.Message);
        }

        SetRunning(false);
        if (ExitCode == 0)
        {
            status.ForeColor = Color.DarkGreen;
            status.Text = log.Text.Contains("Restart Windows")
                ? "Done. Restart Windows, then open Wave Link."
                : "Done. Wave Link is installed.";
            if (log.Text.Contains("backup was not restored"))
            {
                status.Text += "\nYour newer settings were kept. The details below show where the older backup is.";
            }
        }
        else
        {
            status.ForeColor = Color.Firebrick;
            // The script explains these codes at the top of Main
            string result = ExitCode == 2 ? "Wave Link is installed, but the setup did not finish. Click Install Wave Link again.\n"
                : ExitCode == 3 ? "Your old Wave Link was removed, but the new one is not installed yet. Click Install Wave Link again.\n"
                : "Not installed. ";
            status.Text = result + FindReason();
        }
    }

    void SetRunning(bool value)
    {
        running = value;
        progress.Visible = value;
        browse.Enabled = install.Enabled = close.Enabled = copy.Enabled = !value;
    }

    // The script prints the reason on the line after its error heading
    string FindReason()
    {
        string reason = log.Lines
            .SkipWhile(line => !line.Contains("[FATAL ERROR]"))
            .Skip(1)
            .FirstOrDefault(line => line.Trim() != "");
        return reason ?? "Click Copy details and send them to whoever is helping you.";
    }

    int RunScript(string installer)
    {
        string folder = Path.Combine(Path.GetTempPath(), "wavelink_app_" + Guid.NewGuid().ToString("N"));
        string script = Path.Combine(folder, "wavelink_win10_patcher.ps1");
        byte[] content;
        using (var resource = Assembly.GetExecutingAssembly().GetManifestResourceStream("patcher.ps1"))
        using (var memory = new MemoryStream())
        {
            resource.CopyTo(memory);
            content = memory.ToArray();
        }

        Directory.CreateDirectory(folder);
        try
        {
            File.WriteAllBytes(script, content);

            // The temp folder is writable without administrator rights, so make sure nothing else swaps the script before it runs
            using (new FileStream(script, FileMode.Open, FileAccess.Read, FileShare.Read))
            {
                if (!File.ReadAllBytes(script).SequenceEqual(content)) throw new IOException("Another program changed the patcher's script.");
                return RunPowerShell(script, installer);
            }
        }
        finally
        {
            try { Directory.Delete(folder, true); } catch (IOException) { } catch (UnauthorizedAccessException) { }
        }
    }

    int RunPowerShell(string script, string installer)
    {
        var start = new ProcessStartInfo
        {
            FileName = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe"),
            Arguments = "-NoProfile -ExecutionPolicy Bypass -File \"" + script + "\" \"" + installer + "\"",
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            StandardOutputEncoding = Encoding.GetEncoding(GetOEMCP()),
            StandardErrorEncoding = Encoding.GetEncoding(GetOEMCP())
        };

        using (var process = new Process { StartInfo = start })
        {
            DataReceivedEventHandler show = (sender, e) =>
            {
                if (e.Data != null) BeginInvoke(new Action<string>(AddLine), e.Data);
            };
            process.OutputDataReceived += show;
            process.ErrorDataReceived += show;
            process.Start();
            process.BeginOutputReadLine();
            process.BeginErrorReadLine();

            process.StandardInput.Close();
            process.WaitForExit();
            return process.ExitCode;
        }
    }

    void AddLine(string line)
    {
        log.AppendText(line + Environment.NewLine);
    }

    void CopyDetails()
    {
        try
        {
            Clipboard.SetText(status.Text + Environment.NewLine + Environment.OSVersion + Environment.NewLine + Environment.NewLine + log.Text);
            copy.Text = "Copied";
        }
        catch (ExternalException)
        {
            MessageBox.Show(this, "Another program is using the clipboard. Please try again.", Text);
        }
    }

    // Stopping halfway could leave Wave Link removed but not yet installed again
    void OnClosing(object sender, FormClosingEventArgs e)
    {
        if (running && e.CloseReason == CloseReason.UserClosing)
        {
            e.Cancel = true;
            MessageBox.Show(this, "Wave Link is still being installed. Please wait until it has finished.", Text);
        }
    }
}
