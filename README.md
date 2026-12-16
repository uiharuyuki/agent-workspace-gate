# Agent Workspace Gate

CodexとClaude Code向けのWindowsツールです。ローカル作業を始めるときに、成果物を確認しやすいフォルダーを自分で選べます。アプリの既定の作業場所に成果物が溜まるのを抑えるためのツールです。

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

`Check` は対象アプリと想定保存先を表示します。`Test` はこのPCの一時フォルダーで、選択先の判定、フォルダー作成の拒否、解除を検証します。`Install` は、作業先をその都度選ぶ **Choose Workspace** をスタートメニューの **Agent Workspace Gate** に追加します。

上書き更新する場合は、旧版を `Uninstall` で解除してから再導入してください。

Windowsがダウンロードされたスクリプトをブロックした場合は、ポリシーを変える前に、ダウンロード元とソースを確認してください。実行ポリシーの扱いは [Microsoftの公式案内](https://learn.microsoft.com/powershell/module/microsoft.powershell.utility/unblock-file) を参照してください。

## 作業を始める

- スタートメニューから対象アプリの **Choose Workspace** を開き、既存のローカルフォルダーを選びます。ダウンロードを含め、Cドライブでも別ドライブでも選べます。
- 既定の作業先はありません。作業用のフォルダーを自動作成せず、選択をキャンセルするとランチャーは終了します。専用のプロジェクトを事前登録する必要はありません。
- Codex Appの「このPC」から直接始める場合も、作業先のフォルダーを選んでから送信します。同じ場所を繰り返し使うなら、アプリ内でローカルプロジェクトとして登録できます。
- Claude Desktopで作業先の信頼確認が表示されたら、表示されたフォルダーを確認してください。その後も「フォルダーなし」になる場合は、Code画面のフォルダー欄から同じフォルダーを選び直してから始めます。

## 任意のアクセス制限

アプリ自身が作業先を自動作成する場所を制限したい場合は、対象アプリの保存先が次の既定値であることを確認してから、アプリを閉じて適用します。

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

制限を適用した後、Codex Appのローカル新規チャットをプロジェクト未指定で開くと、最初の送信時などに `EPERM` が出る場合があります。フォルダーを選んでから開始してください。アクセス制限は既定のフォルダだけを対象とし、Cドライブ全体での書き込みを制限するものではありません。Claude Code CLIを別経路から直接起動すると、専用ランチャーの判定は適用されません。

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
