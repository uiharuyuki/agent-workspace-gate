using System;
using System.ComponentModel;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Windows.Forms;
using Microsoft.Win32.SafeHandles;

internal static class ClaudeWorkspaceLauncher
{
#if CLAUDE_DESKTOP
    private const string Product = "Claude Desktop Code";
#else
    private const string Product = "Claude Code CLI";
#endif
    private const string Title = Product + " - 作業先を選択";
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
                bool openOrdinaryChat;
                string selected = AskForWorkspace(out openOrdinaryChat);
#if CLAUDE_DESKTOP
                if (openOrdinaryChat)
                {
                    Process.Start(new ProcessStartInfo("claude://claude.ai/new") { UseShellExecute = true });
                    return 0;
                }
#endif
                if (selected == null)
                    return 0;
                path = ResolveNonCWorkspace(selected);
            }

            LaunchClaude(path);
            return 0;
        }
        catch (Exception error)
        {
            if (!checkOnly)
                MessageBox.Show(Product + "の起動に失敗しました。\r\n" + error.Message,
                    Title, MessageBoxButtons.OK, MessageBoxIcon.Error);
            return 3;
        }
    }

    private static void LaunchClaude(string path)
    {
#if CLAUDE_DESKTOP
        string link = "claude://code/new?folder=" + Uri.EscapeDataString(path);
        Process.Start(new ProcessStartInfo(link) { UseShellExecute = true });
#else
        string home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        string executable = Path.Combine(home, ".local", "bin", "claude.exe");
        if (!File.Exists(executable))
            throw new FileNotFoundException("ユーザー用のClaude Code CLIを見つけられませんでした。", executable);
        Process.Start(new ProcessStartInfo(executable)
        {
            WorkingDirectory = path,
            UseShellExecute = true
        });
#endif
    }

    private static string AskForWorkspace(out bool openOrdinaryChat)
    {
        Application.EnableVisualStyles();
        string selected = null;
        using (var prompt = new Form
        {
            Text = Title,
            StartPosition = FormStartPosition.CenterScreen,
            FormBorderStyle = FormBorderStyle.FixedDialog,
#if CLAUDE_DESKTOP
            ClientSize = new Size(525, 138),
#else
            ClientSize = new Size(460, 138),
#endif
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
#if CLAUDE_DESKTOP
                Text = "ローカルのCode作業は、Cドライブ以外のフォルダーを選んで開始。\r\n相談だけなら、作業先を指定せず通常チャットを開けます。",
                Size = new Size(485, 55),
#else
                Text = "Cドライブ以外の作業先を選んでください。\r\n選択するまで" + Product + "は開きません。",
                Size = new Size(420, 55),
#endif
                Location = new Point(20, 22),
            };
            var browse = new Button
            {
                Text = "フォルダーを選択…",
#if CLAUDE_DESKTOP
                Location = new Point(20, 89),
#else
                Location = new Point(172, 89),
#endif
                Size = new Size(145, 29)
            };
            var cancel = new Button
            {
                Text = "キャンセル",
#if CLAUDE_DESKTOP
                Location = new Point(391, 89),
#else
                Location = new Point(326, 89),
#endif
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
            prompt.Controls.AddRange(new Control[] { instruction, browse, cancel });
#if CLAUDE_DESKTOP
            var chat = new Button
            {
                Text = "通常チャットを開く",
                Location = new Point(174, 89),
                Size = new Size(165, 29),
                TabIndex = 1,
                DialogResult = DialogResult.Ignore
            };
            browse.TabIndex = 0;
            cancel.TabIndex = 2;
            prompt.Controls.Add(chat);
#endif
            prompt.AcceptButton = browse;
            prompt.CancelButton = cancel;
            DialogResult result = prompt.ShowDialog();
            openOrdinaryChat = result == DialogResult.Ignore;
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
