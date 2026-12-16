using System;
using System.ComponentModel;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Windows.Forms;
using Microsoft.Win32.SafeHandles;

internal static class CodexWorkspaceLauncher
{
    private const string Title = "Codex - 作業先を選択";
    private const uint BackupSemantics = 0x02000000;
    private const uint VolumeNameGuid = 1;
    private const string ExtendedPrefix = @"\\?\";

    [STAThread]
    private static int Main(string[] args)
    {
        bool checkOnly = args.Length == 2 && args[0] == "--check";
        string candidate = checkOnly ? args[1] : args.Length == 1 ? args[0] : null;
        try
        {
            string path = ResolveNonCWorkspace(candidate);
            if (checkOnly)
                return path == null ? 2 : 0;

            path = ResolveNonCWorkspace(path);
            while (path == null)
            {
                bool openWithoutWorkspace;
                string selected = AskForWorkspace(out openWithoutWorkspace);
                if (openWithoutWorkspace)
                {
                    OpenDesktop();
                    return 0;
                }
                if (selected == null)
                    return 0;
                path = ResolveNonCWorkspace(selected);
            }

            string link = "codex://threads/new?path=" + Uri.EscapeDataString(path);
            Process.Start(new ProcessStartInfo(link) { UseShellExecute = true });
            return 0;
        }
        catch (Exception error)
        {
            if (!checkOnly)
                MessageBox.Show("Codexの起動に失敗しました。\r\n" + error.Message,
                    Title, MessageBoxButtons.OK, MessageBoxIcon.Error);
            return 3;
        }
    }

    private static void OpenDesktop()
    {
        string localData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        string executable = Path.Combine(localData, "Microsoft", "WindowsApps", "chatgpt-desktop.exe");
        if (!File.Exists(executable))
            throw new FileNotFoundException("ChatGPTデスクトップ版の起動先を見つけられませんでした。", executable);
        Process.Start(new ProcessStartInfo(executable) { UseShellExecute = true });
    }

    private static string AskForWorkspace(out bool openWithoutWorkspace)
    {
        Application.EnableVisualStyles();
        string selected = null;
        using (var prompt = new Form
        {
            Text = Title,
            StartPosition = FormStartPosition.CenterScreen,
            FormBorderStyle = FormBorderStyle.FixedDialog,
            ClientSize = new Size(525, 138),
            MaximizeBox = false,
            MinimizeBox = false
        })
        using (var picker = new FolderBrowserDialog
        {
            Description = "Cドライブ以外の、既存の作業フォルダを選んでください。",
            ShowNewFolderButton = false
        })
        {
            var instruction = new Label
            {
                Text = "ローカル作業は、Cドライブ以外のフォルダーを選んで開始。\r\n相談だけなら、作業先なしで開いてアプリ内でChatGPTを選んでください。",
                Location = new Point(20, 22),
                Size = new Size(485, 55)
            };
            var browse = new Button
            {
                Text = "フォルダーを選択…",
                Location = new Point(20, 89),
                Size = new Size(145, 29)
            };
            var openDesktop = new Button
            {
                Text = "作業先なしで開く",
                Location = new Point(174, 89),
                Size = new Size(165, 29),
                DialogResult = DialogResult.Ignore
            };
            var cancel = new Button
            {
                Text = "キャンセル",
                Location = new Point(391, 89),
                Size = new Size(114, 29),
                DialogResult = DialogResult.Cancel
            };
            browse.Click += delegate
            {
                if (picker.ShowDialog(prompt) != DialogResult.OK)
                    return;
                selected = ResolveNonCWorkspace(picker.SelectedPath);
                if (selected == null)
                {
                    MessageBox.Show(prompt, "Cドライブ以外に実体があり、現在アクセスできるローカルフォルダを選んでください。",
                        Title, MessageBoxButtons.OK, MessageBoxIcon.Warning);
                    return;
                }
                prompt.DialogResult = DialogResult.OK;
            };
            prompt.Controls.AddRange(new Control[] { instruction, browse, openDesktop, cancel });
            prompt.AcceptButton = browse;
            prompt.CancelButton = cancel;
            DialogResult result = prompt.ShowDialog();
            openWithoutWorkspace = result == DialogResult.Ignore;
            return result == DialogResult.OK ? selected : null;
        }
    }

    private static string ResolveNonCWorkspace(string candidate)
    {
        if (!IsLocalNonCPath(candidate))
            return null;

        try
        {
            string fullPath = Path.GetFullPath(candidate);
            if (!IsLocalNonCPath(fullPath) || !Directory.Exists(fullPath))
                return null;

            using (SafeFileHandle target = OpenDirectory(fullPath))
            using (SafeFileHandle cDrive = OpenDirectory(@"C:\"))
            {
                string targetVolume = GetVolumeName(GetFinalPath(target, VolumeNameGuid));
                string cVolume = GetVolumeName(GetFinalPath(cDrive, VolumeNameGuid));
                if (targetVolume == null || cVolume == null ||
                    string.Equals(targetVolume, cVolume, StringComparison.OrdinalIgnoreCase))
                    return null;

                string resolved = GetFinalPath(target, 0);
                if (resolved.StartsWith(ExtendedPrefix, StringComparison.Ordinal))
                    resolved = resolved.Substring(ExtendedPrefix.Length);
                return IsLocalNonCPath(resolved) && Directory.Exists(resolved) ? resolved : null;
            }
        }
        catch (ArgumentException) { return null; }
        catch (IOException) { return null; }
        catch (UnauthorizedAccessException) { return null; }
        catch (Win32Exception) { return null; }
        catch (NotSupportedException) { return null; }
    }

    private static bool IsLocalNonCPath(string path)
    {
        if (string.IsNullOrEmpty(path) || path.Length < 3)
            return false;
        char drive = char.ToUpperInvariant(path[0]);
        return drive >= 'A' && drive <= 'Z' && drive != 'C' && path[1] == ':' &&
            (path[2] == '\\' || path[2] == '/');
    }

    private static string GetVolumeName(string path)
    {
        int end = path.IndexOf('}');
        if (!path.StartsWith(@"\\?\Volume{", StringComparison.OrdinalIgnoreCase) || end < 0)
            return null;
        return path.Substring(0, end + 1);
    }

    private static SafeFileHandle OpenDirectory(string path)
    {
        SafeFileHandle handle = CreateFile(path, 0, 7, IntPtr.Zero, 3, BackupSemantics, IntPtr.Zero);
        if (!handle.IsInvalid)
            return handle;
        int error = Marshal.GetLastWin32Error();
        handle.Dispose();
        throw new Win32Exception(error);
    }

    private static string GetFinalPath(SafeFileHandle handle, uint flags)
    {
        var buffer = new StringBuilder(512);
        uint length = GetFinalPathNameByHandle(handle, buffer, (uint)buffer.Capacity, flags);
        if (length >= buffer.Capacity && length < 32768)
        {
            buffer = new StringBuilder((int)length + 1);
            length = GetFinalPathNameByHandle(handle, buffer, (uint)buffer.Capacity, flags);
        }
        if (length == 0)
            throw new Win32Exception(Marshal.GetLastWin32Error());
        if (length >= buffer.Capacity)
            throw new PathTooLongException();
        return buffer.ToString();
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern SafeFileHandle CreateFile(string name, uint access, uint share,
        IntPtr security, uint disposition, uint flags, IntPtr template);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern uint GetFinalPathNameByHandle(SafeFileHandle handle,
        StringBuilder path, uint capacity, uint flags);
}
