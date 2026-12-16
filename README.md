# Agent Workspace Gate

CodexとClaude Code向けのWindowsツール。既定の保存先に作業フォルダや成果物が溜まるのを防ぎます。相談は作業先を指定せずに始められ、ローカル作業はCドライブ以外の任意のフォルダを選んで開始できます。

Codex App、Claude Code CLI、Claude DesktopのCodeタブに対応した専用ランチャーを用意します。Codex AppとClaude Desktopには、作業先を省略したときにCドライブの既定の場所へ作業フォルダを自動作成するのを防ぐ、任意のアクセス制限も用意します。

## 前提

- Windows、C: があるPC、対象アプリの通常インストール。アクセス制限にはC:のNTFSが必要です。
- PowerShell 7と、Windows付属の .NET Framework C# コンパイラで検証しています。Windows PowerShell 5.1を使う場合も、組織や端末の実行ポリシーに従ってください。管理者としての実行は不要です。
- Claude Code CLIは `%USERPROFILE%\.local\bin\claude.exe` にインストールされた公式のネイティブ版を対象にします。Claude DesktopはMicrosoft Store形式のWindows版を対象にします。
- インストーラーは各アプリをインストールしません。アプリの準備はそれぞれの公式手順に従ってください。

## 導入

まずソースを確認し、PowerShellでこのリポジトリを開きます。

```powershell
.\WorkspaceGate.ps1 -Action Check
.\WorkspaceGate.ps1 -Action Test
.\WorkspaceGate.ps1 -Action Install
```

`Check` は対象アプリと想定保存先を表示します。`Test` はこのPCの一時フォルダに模擬環境を作り、選択先の判定、フォルダ作成の拒否、解除を検証してから削除します。`Install` は検出したアプリの入口をスタートメニューの **Agent Workspace Gate** フォルダに追加します。

Windowsがダウンロードされたスクリプトをブロックした場合は、ポリシーを変える前に、ダウンロード元とソースを確認してください。実行ポリシーの扱いは [Microsoftの公式案内](https://learn.microsoft.com/powershell/module/microsoft.powershell.utility/unblock-file) を参照してください。

## 任意のアクセス制限

ランチャーだけでも、入口からの作業にはCドライブを選べません。アプリ内から直接始めた作業先未指定のセッションにも制限をかけるときだけ、対象アプリの保存先が次の既定値であることを確認してから、アプリを閉じて適用します。

| 対象 | 制限するフォルダ |
| --- | --- |
| Codex | `%USERPROFILE%\Documents\Codex` とその直下の既存の日付フォルダ |
| Claude Desktop | `%LOCALAPPDATA%\Claude-Data\<パッケージファミリー名>\scratch-workspaces` |

```powershell
.\WorkspaceGate.ps1 -Action ApplyGuard -Component Codex -ConfirmDefaultWorkspace
.\WorkspaceGate.ps1 -Action ApplyGuard -Component ClaudeDesktop -ConfirmDefaultWorkspace
.\WorkspaceGate.ps1 -Action Status
```

アプリ標準の保存先を変えている場合や、別の手段で保存先が管理されている場合は、このアクセス制限を適用しないでください。Claude Desktopの一時作業先に既存データがある場合は、アクセス制限の適用を中止します。既存の履歴・アプリ設定は変更しません。

制限を適用した後、Codex Appのローカル新規チャットをプロジェクト未指定で開くと、最初の送信時などに `EPERM` が出る場合があります。相談は通常チャット、ローカル作業は専用ランチャーから開始してください。アクセス制限は既定のフォルダだけを対象とし、Cドライブ全体での書き込みを制限するものではありません。Claude Code CLIを別経路から直接起動すると、専用ランチャーの判定は適用されません。

## 解除

```powershell
.\WorkspaceGate.ps1 -Action RemoveGuard -Component Codex
.\WorkspaceGate.ps1 -Action RemoveGuard -Component ClaudeDesktop
.\WorkspaceGate.ps1 -Action Uninstall
```

`Uninstall` はこのツールが適用した権限を復元してから、このツールのランチャーとショートカットを取り除きます。権限が導入後に別の操作で変わっていた場合は停止し、復元用のファイルをそのPCに残します。

## 検証範囲

ローカルの仮フォルダとランチャーのパス判定を検証します。別PCのアプリバージョンや管理ポリシー、実作業の保存先は、各PCで確認してください。本ツールはOpenAIおよびAnthropicの公式製品ではありません。

## ライセンス

[MIT License](LICENSE) で配布しています。
