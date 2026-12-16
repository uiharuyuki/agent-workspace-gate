using System;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Windows.Forms;
using Microsoft.Win32.SafeHandles;

internal static class WorkspaceFolders
{
    private const string ExtendedPrefix = @"\\?\";

    internal static string ResolveLocal(string candidate)
    {
        if (!IsLocalDrivePath(candidate))
            return null;
        try
        {
            string fullPath = Path.GetFullPath(candidate);
            if (!Directory.Exists(fullPath))
                return null;

            using (SafeFileHandle handle = CreateFile(fullPath, 0, 7, IntPtr.Zero, 3, 0x02000000, IntPtr.Zero))
            {
                if (handle.IsInvalid)
                    return null;
                var buffer = new StringBuilder(512);
                uint length = GetFinalPathNameByHandle(handle, buffer, (uint)buffer.Capacity, 0);
                if (length >= buffer.Capacity && length < 32768)
                {
                    buffer = new StringBuilder((int)length + 1);
                    length = GetFinalPathNameByHandle(handle, buffer, (uint)buffer.Capacity, 0);
                }
                if (length == 0 || length >= buffer.Capacity)
                    return null;
                string resolved = buffer.ToString();
                if (resolved.StartsWith(ExtendedPrefix, StringComparison.Ordinal))
                    resolved = resolved.Substring(ExtendedPrefix.Length);
                return IsLocalDrivePath(resolved) ? resolved : null;
            }
        }
        catch (ArgumentException) { return null; }
        catch (IOException) { return null; }
        catch (UnauthorizedAccessException) { return null; }
        catch (Win32Exception) { return null; }
        catch (NotSupportedException) { return null; }
    }

    private static bool IsLocalDrivePath(string path)
    {
        if (string.IsNullOrEmpty(path) || path.Length < 3)
            return false;
        char drive = char.ToUpperInvariant(path[0]);
        return drive >= 'A' && drive <= 'Z' && path[1] == ':' && (path[2] == '\\' || path[2] == '/');
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern SafeFileHandle CreateFile(string name, uint access, uint share,
        IntPtr security, uint disposition, uint flags, IntPtr template);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern uint GetFinalPathNameByHandle(SafeFileHandle handle,
        StringBuilder path, uint capacity, uint flags);
}

internal static class WorkspaceLauncher
{
    internal static int Run(string[] args, string title, Action<string> openWorkspace)
    {
        bool checkPath = args.Length > 0 && args[0] == "--check";
        try
        {
            if (checkPath)
                return args.Length == 2 && WorkspaceFolders.ResolveLocal(args[1]) != null ? 0 : 2;

            string path = args.Length == 1 ? WorkspaceFolders.ResolveLocal(args[0]) : null;
            if (path == null)
                path = ChooseWorkspace(title, args.Length != 0);
            if (path != null)
                openWorkspace(path);
            return 0;
        }
        catch (Exception error)
        {
            if (!checkPath)
                MessageBox.Show("起動に失敗しました。\r\n" + error.Message,
                    title, MessageBoxButtons.OK, MessageBoxIcon.Error);
            return 3;
        }
    }

    private static string ChooseWorkspace(string title, bool unavailable)
    {
        Application.EnableVisualStyles();
        using (var picker = new FolderBrowserDialog
        {
            Description = "作業に使う既存のローカルフォルダーを選んでください。",
            ShowNewFolderButton = false
        })
        {
            if (unavailable)
                ShowInvalidWorkspace(title);
            while (picker.ShowDialog() == DialogResult.OK)
            {
                string path = WorkspaceFolders.ResolveLocal(picker.SelectedPath);
                if (path != null)
                    return path;
                ShowInvalidWorkspace(title);
            }
            return null;
        }
    }

    private static void ShowInvalidWorkspace(string title)
    {
        MessageBox.Show("現在アクセスできるローカルフォルダーを選んでください。",
            title, MessageBoxButtons.OK, MessageBoxIcon.Warning);
    }
}
