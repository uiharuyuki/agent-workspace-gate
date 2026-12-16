using System;
using System.Diagnostics;

internal static class CodexWorkspaceLauncher
{
    [STAThread]
    private static int Main(string[] args)
    {
        return WorkspaceLauncher.Run(args, "Codex - 作業先を選択", OpenWorkspace);
    }

    private static void OpenWorkspace(string path)
    {
        string link = "codex://threads/new?path=" + Uri.EscapeDataString(path);
        Process.Start(new ProcessStartInfo(link) { UseShellExecute = true });
    }
}
