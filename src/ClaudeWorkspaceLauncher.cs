using System;
using System.Diagnostics;
using System.IO;

internal static class ClaudeWorkspaceLauncher
{
    [STAThread]
    private static int Main(string[] args)
    {
#if CLAUDE_DESKTOP
        return WorkspaceLauncher.Run(args, "Claude Desktop Code - 作業先を選択", OpenWorkspace);
#else
        return WorkspaceLauncher.Run(args, "Claude Code CLI - 作業先を選択", OpenWorkspace);
#endif
    }

    private static void OpenWorkspace(string path)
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
}
