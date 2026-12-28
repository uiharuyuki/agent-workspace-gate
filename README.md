# Agent Workspace Gate

Codex、Claude Desktop、Claude Code CLI 用の Windows ツールです。作業先を選ぶランチャーを追加し、対応アプリの既定作業場所で新しい作業フォルダーが作られることを制限できます。

## インストール

1. GitHub の Releases から ZIP をダウンロードします。
2. ZIP を展開します。
3. `Install.cmd` をダブルクリックします。管理者権限は不要です。

Windows SmartScreen やダウンロードファイルのブロックが表示されることがあります。配布元と ZIP の内容を確認してください。必要なら ZIP または展開したファイルのプロパティから「ブロックの解除」を選んでください。Install.cmd はこの起動中の PowerShell プロセスに限り `-ExecutionPolicy Bypass` を指定します。システム全体の実行ポリシーは変更しません。

インストール時は対応アプリの検出、ランチャーのビルドとテスト、スタートメニューへの登録を行います。Codex（ChatGPT）や Claude Desktop が起動中の場合は、終了するよう案内します。結果はアプリごとに「制限あり」「ランチャーのみ」「未対応」「要確認」と理由で表示します。

旧版が入っている場合も、そのまま `Install.cmd` を実行すれば、権限を元に戻してから入れ直します。「要確認」は以前の制限を元に戻せなかった状態です。表示されたフォルダーの権限を確認してください。

## 何が制限されるか

- Codex: `%USERPROFILE%\Documents\Codex` と既存の日付フォルダー
- Claude Desktop: `%APPDATA%\Claude\scratch-workspaces` および存在する `%LOCALAPPDATA%\Claude-Data\<パッケージファミリー>\scratch-workspaces` のルート、GUID 形式の account / org フォルダー
- Claude Code CLI: 作業先を選ぶランチャーのみ

Claude Desktop の既存セッションフォルダーやその ACL、内容には触れません。制限は対象場所での新規フォルダー作成を拒否します。作業するときはスタートメニューの「Choose Workspace」から既存のローカルフォルダーを選んでください。

## 注意点

Claude Desktop の保存先判定は、公開仕様ではないアプリ内フォルダー構成に依存します。アプリ更新で構成が変わると制限が効かなくなる可能性があります。アカウントを切り替えた後や `Status` の `GuardActive` が `False` の場合は、アプリを閉じて `Install.cmd` を再実行してください。Codex の制限は従来どおりです。アクセス制限には C: の NTFS が必要です。環境変数 `CLAUDE_USER_DATA_DIR` を設定している場合、Claude Desktop の制限は設定しません。

## 解除

展開したフォルダーの `Uninstall.cmd` をダブルクリックすると、保存した ACL を復元してランチャーとショートカットを削除します。ACL に導入後の変更が見つかった場合は復元を止め、回復用 journal を残します。

Windows の「設定 > アプリ」からも解除できます（ZIP の展開先を削除した後でも可能です）。

## 上級者向け

PowerShell から状態確認・テストを実行できます。

```powershell
.\WorkspaceGate.ps1 -Action Check
.\WorkspaceGate.ps1 -Action Test
.\WorkspaceGate.ps1 -Action Status
```

本ツールは OpenAI および Anthropic の公式製品ではありません。MIT License で配布しています。
