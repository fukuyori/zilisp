# Linux マシンでの試験と CI の分担

[English](linux-test.md)

GitHub の標準の実行環境は、ネイティブ試験（`zig build native-test`）には遅い。2026-11-12 の実行では、ネイティブ試験が ubuntu で 1 時間 14 分、windows で 2 時間 04 分、macOS で 3 時間 02 分かかった。そこで、重い試験は push の前に手元の機械で行い、CI の負担を減らす。

## 分担

| 場所 | いつ | 内容 |
|---|---|---|
| Windows と Linux（標準：`scripts/test-prepush.ps1`） | push の前 | fmt、`zig build test`、`lang-test`、`native-test` |
| Linux マシン（`scripts/test-linux.ps1`） | Linux だけを試験したいとき | fmt、`zig build test`、`lang-test`、`native-test` |
| CI（`test.yml`）、push・pull request | 自動 | 3 つの OS で fmt・`test`・`lang-test`。`native-test` は実行しない |
| CI（`test.yml`）、タグ・手動の実行 | `release.yml` からの呼び出し、`workflow_dispatch` | 3 つの OS で、`native-test` を含む全部の試験 |

CI は、文書だけの変更（`docs/` と `*.md`）では動かない。同じブランチに新しい push が来ると、古い実行は取り消される（実行中のタグの実行は取り消さない。同じグループで待っている実行は、さらに新しい実行に置き換わることがある）。3 つの OS でネイティブ試験をしたいときは、GitHub の Actions の画面から `test` を手動で実行する（`gh workflow run test.yml`）。

## Linux マシンの準備

- Zig は `build.zig.zon` の `minimum_zig_version` と同じ版を入れる。
- リポジトリを clone し、`flock`（util-linux）を用意する。完全なコミット ID ごとの `refs/zilisp-test/<ID>` に push し、固定の専用 worktree `.work/linux-test` で試験する。利用者の作業ツリーは checkout せず、変更しない。専用 worktree の作成から試験終了まで排他し、使用中は待つ。専用 worktree が汚れていれば止まる。キャッシュは保持する。排他中に今回以外の `refs/zilisp-test/*` を削除し、今回の ref も終了時に排他を持ったまま削除する。削除に失敗した場合は警告を出すが、試験結果は変えない。共通 Git ディレクトリ、worktree のパス、checkout 後の HEAD が期待値と異なる場合は、期待値と実際の値を標準エラーに出して止まる。
- Windows から鍵で ssh 接続できるようにする。スクリプトは Windows の OpenSSH（`C:\Windows\System32\OpenSSH\ssh.exe`）を使う。Git for Windows に同梱の ssh は、鍵の場所が違うため使わない。

以前の版が作ったブランチ `linux-test` は不要なので、`git branch -D linux-test` で消してよい。

## 使い方

push の前の標準手順は `test-prepush.ps1` である。

接続先は、公開リポジトリに書かないため、環境変数で指定する（PowerShell のプロファイルに書いておくとよい）。

```powershell
$env:ZILISP_LINUX_HOST = 'user@host'                 # ssh の接続先
$env:ZILISP_LINUX_REPO = '/home/user/path/to/zilisp' # Linux マシンのリポジトリの絶対パス
```

```powershell
./scripts/test-prepush.ps1
```

## Windows と Linux の並行実行

`./scripts/test-prepush.ps1` で選択した環境を別プロセスで開始する。`-Optimize ReleaseFast` も指定できる。

開始前に `git status --porcelain` を確認し、未コミットの変更があれば試験を始めず、0 以外の終了コードで止まる。`-AllowDirty` を指定した場合だけ、警告を出して続ける。`.work/` は `.gitignore` の対象であり、ログの作成では汚れない。

`-Steps` の既定は `test`・`lang-test`・`native-test` であり、両環境に同じ指定を渡す。名前の検査は `test-linux.ps1` と同じで、小文字の英字で始まり、小文字の英数字とハイフンのみを許す。fmt は常に検査する。`-SkipLinux` は Windows だけ、`-SkipWindows` は Linux だけを実行する。両方の指定はエラーとなり、試験を開始しない。

```powershell
./scripts/test-prepush.ps1 -Steps test,lang-test -Optimize ReleaseFast
./scripts/test-prepush.ps1 -SkipLinux
./scripts/test-prepush.ps1 -SkipWindows
./scripts/test-prepush.ps1 -AllowDirty
```

ログは `.work/prepush/<実行ID>/windows.log` と `linux.log` に保存し、最後に各環境の成否・各ステップの秒数・ログの場所を表示する。片方が失敗しても開始済みの全試験の終了を待ち、終了コードを 0 以外にする。開始前の失敗では未実行のステップの時間は表示されない。

Linux はコミット済み HEAD、Windows は現在の作業ツリーを試験する。同じ内容を試験するには変更をコミットしてから実行し、実行中は編集しない。

両環境のステップ表示は `STEP <名前> exit=<n> seconds=<n>` である。

## Linux だけを直接試験する場合

Linux だけを直接試験する場合は、`test-linux.ps1` を使う。

```powershell
./scripts/test-linux.ps1                                   # fmt・test・lang-test・native-test（Debug）
./scripts/test-linux.ps1 -Steps native-test -Optimize ReleaseFast
```

`test-linux.ps1` が試験するのはコミット済みの HEAD だけである。作業ツリーに未コミットの変更があるときは、警告を出したうえで HEAD を試験する。ステップごとの秒数と、合計の秒数を表示する。失敗すると、終了コードは 0 以外になる。
