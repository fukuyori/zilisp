<#
.SYNOPSIS
  今のコミット（HEAD）を ssh で Linux マシンへ送り、そこで試験を実行する。

.DESCRIPTION
  push の前に、手元の Windows の試験と並行して Linux の試験を行うためのもの（docs/linux-test.ja.md）。

  HEAD を refs/zilisp-test/<完全なコミット ID> に送り、専用 worktree .work/linux-test で試験する。
  flock で排他し、使用中は待つ。利用者の作業ツリーは checkout せず、変更しない。
  専用 worktree に未コミットの変更があれば止まる。専用 ref は排他中に削除する。
  試験するのはコミット済み HEAD だけである。

  接続先は環境変数で指定する（公開リポジトリに書かないため）。
    ZILISP_LINUX_HOST  ssh の接続先（例：user@host）
    ZILISP_LINUX_REPO  Linux マシンのリポジトリの絶対パス
  ssh は Windows の OpenSSH（C:\Windows\System32\OpenSSH\ssh.exe）を使う。Git for Windows 同梱の ssh は鍵の場所が違うため。

.PARAMETER Steps
  実行する zig build のステップ。既定は test・lang-test・native-test。

.PARAMETER Optimize
  native-test の最適化モード（zig build native-test -Doptimize=...）。既定は Debug。

.EXAMPLE
  ./scripts/test-linux.ps1
  ./scripts/test-linux.ps1 -Steps native-test -Optimize ReleaseFast
#>
[CmdletBinding()]
param(
    [string[]]$Steps = @('test', 'lang-test', 'native-test'),
    [ValidateSet('Debug', 'ReleaseSafe', 'ReleaseFast', 'ReleaseSmall')]
    [string]$Optimize = 'Debug'
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
function Quote-Shell([string]$Value) {
    return "'" + $Value.Replace("'", "'\''") + "'"
}
$linuxHost = $env:ZILISP_LINUX_HOST
$linuxRepo = $env:ZILISP_LINUX_REPO
if (-not $linuxHost -or -not $linuxRepo -or -not $linuxRepo.StartsWith('/')) {
    throw '環境変数 ZILISP_LINUX_HOST（例：user@host）と ZILISP_LINUX_REPO（リポジトリの絶対パス）を設定してください。'
}
if ($linuxHost.StartsWith('-')) { throw '不正な ssh 接続先です。' }
foreach ($s in $Steps) {
    if ($s -notmatch '^[a-z][a-z0-9-]*$') { throw "ステップの名前が正しくありません：$s" }
}

$ssh = Join-Path $env:SystemRoot 'System32\OpenSSH\ssh.exe'
if (-not (Test-Path $ssh)) { throw "Windows の OpenSSH が見つかりません：$ssh" }

$repo = Resolve-Path (Join-Path $PSScriptRoot '..')
$savedConsoleOutputEncoding = [Console]::OutputEncoding
$savedOutputEncoding = $OutputEncoding
Push-Location $repo
try {
    # Native stdout/stderr decoding and pipeline stdin must both use UTF-8,
    # including in Start-Job processes whose console encoding may be cp932.
    [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
    $OutputEncoding = [System.Text.UTF8Encoding]::new($false)
    $head = git rev-parse --verify HEAD
    if ($LASTEXITCODE -ne 0) { throw 'HEAD の取得に失敗しました。' }
    $head = "$head".Trim()
    if ($head -notmatch '^(?:[0-9a-f]{40}|[0-9a-f]{64})$') { throw '不正なコミット ID です。' }
    $subject = git log -1 --format=%s
    if ($LASTEXITCODE -ne 0) { throw 'git log が失敗しました。' }
    Write-Host "試験するコミット：$head $subject"
    $dirty = git status --porcelain
    if ($LASTEXITCODE -ne 0) { throw 'git status が失敗しました。' }
    if ($dirty) {
        Write-Warning '作業ツリーに未コミットの変更があります。送るのはコミット済みの HEAD だけです。'
    }

    $hadSshCommand = Test-Path Env:GIT_SSH_COMMAND
    $savedSshCommand = $env:GIT_SSH_COMMAND
    try {
        $env:GIT_SSH_COMMAND = '"' + ($ssh.Replace([char]92, '/')) + '" -o BatchMode=yes'
        # host:path は Git がリモートパスを引用する。ssh の引数とは別に扱う。
        git push --quiet -- "${linuxHost}:${linuxRepo}" "${head}:refs/zilisp-test/$head"
        if ($LASTEXITCODE -ne 0) { throw "push が失敗しました（exit $LASTEXITCODE）" }
    }
    finally {
        if ($hadSshCommand) { $env:GIT_SSH_COMMAND = $savedSshCommand }
        else { Remove-Item Env:GIT_SSH_COMMAND -ErrorAction SilentlyContinue }
    }

    # Linux 側で実行するスクリプト（bash）。引数：リポジトリ、最適化、ステップ…
    $remote = @'
set -euo pipefail
repo=$1; commit=$2; optimize=$3; shift 3
cd "$repo"
repo=$(pwd -P)
common=$(git rev-parse --git-common-dir)
exec 9>"$common/zilisp-linux-test.lock"
echo "== waiting for Linux test lock"
flock -x 9
test_ref="refs/zilisp-test/$commit"
delete_test_ref() {
  if ! git -C "$repo" update-ref -d "$1"; then
    echo "Warning: could not delete test ref: $1" >&2
  fi
}
cleanup() {
  result=$?
  trap - EXIT
  delete_test_ref "$test_ref"
  exit "$result"
}
trap cleanup EXIT
stale_refs=$(git for-each-ref --format='%(refname)' refs/zilisp-test/)
while IFS= read -r ref; do
  if [ -n "$ref" ] && [ "$ref" != "$test_ref" ]; then
    delete_test_ref "$ref"
  fi
done <<< "$stale_refs"
work="$repo/.work/linux-test"
mkdir -p "$repo/.work"
if [ ! -e "$work" ]; then
  git worktree add --detach "$work" "$commit"
fi
cd "$work"
expected=$(git -C "$repo" rev-parse --path-format=absolute --git-common-dir)
actual=$(git rev-parse --path-format=absolute --git-common-dir)
if [ "$actual" != "$expected" ]; then
  echo "Git common directory mismatch: expected=$expected actual=$actual" >&2
  exit 3
fi
actual_work=$(git rev-parse --show-toplevel)
if [ "$actual_work" != "$work" ]; then
  echo "Worktree path mismatch: expected=$work actual=$actual_work" >&2
  exit 3
fi
dirty=$(git status --porcelain --untracked-files=all)
if [ -n "$dirty" ]; then
  echo "Dedicated test worktree is dirty: $work" >&2
  exit 3
fi
git checkout --detach "$commit"
actual_commit=$(git rev-parse HEAD)
if [ "$actual_commit" != "$commit" ]; then
  echo "Commit mismatch: expected=$commit actual=$actual_commit" >&2
  exit 3
fi
zig version
status=0
start=$SECONDS
echo "== zig fmt --check"
t=$SECONDS
rc=0
zig fmt --check src tools tests build.zig || rc=$?
echo "STEP fmt exit=$rc seconds=$((SECONDS-t))"
if [ "$rc" -ne 0 ]; then status=1; fi
target="$(uname -m)-linux-gnu.2.28"
for s in "$@"; do
  t=$SECONDS
  echo "== zig build $s"
  rc=0
  if [ "$s" = native-test ]; then
    zig build native-test -Dtarget="$target" -Doptimize="$optimize" || rc=$?
  else
    zig build "$s" -Dtarget="$target" --summary all || rc=$?
  fi
  echo "STEP $s exit=$rc seconds=$((SECONDS-t))"
  if [ "$rc" -ne 0 ]; then status=1; fi
done
echo "== 合計 $((SECONDS - start)) 秒、結果：$([ $status -eq 0 ] && echo 成功 || echo 失敗)"
exit $status
'@
    $remote = ($remote -replace "`r", '') + "`n"

    $arguments = @($linuxRepo, $head, $Optimize) + $Steps
    $command = 'bash -s -- ' + (($arguments | ForEach-Object { Quote-Shell $_ }) -join ' ')
    $remote | & $ssh -o BatchMode=yes -- $linuxHost $command
    $code = $LASTEXITCODE
    if ($code -ne 0) { throw "Linux の試験が失敗しました（exit $code）" }
    Write-Host '完了しました。'
}
finally {
    [Console]::OutputEncoding = $savedConsoleOutputEncoding
    $OutputEncoding = $savedOutputEncoding
    Pop-Location
}
