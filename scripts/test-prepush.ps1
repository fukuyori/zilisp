<#
.SYNOPSIS
  Windows と Linux の push 前の試験を別プロセスで並行実行する。

.DESCRIPTION
  ログは .work/prepush/<実行ID>/ に保存する。Linux はコミット済み HEAD、
  Windows は現在の作業ツリーを試験する。実行中はソースを変更しないこと。
  未コミットの変更があれば開始せずに止まる。-AllowDirty で警告して続ける。
  fmt は常に検査する。選択した環境の失敗は 0 以外の終了コードで返す。

.PARAMETER Steps
  両環境で実行する zig build のステップ。既定は test・lang-test・native-test。
  名前は小文字の英字で始まり、小文字の英数字とハイフンのみを使用する。

.PARAMETER AllowDirty
  未コミットの変更があっても警告を出して続ける。

.PARAMETER SkipLinux
  Linux の試験を省略する。SkipWindows とは併用できない。

.PARAMETER SkipWindows
  Windows の試験を省略する。SkipLinux とは併用できない。

.PARAMETER Optimize
  両環境の native-test の最適化モード。既定は Debug。

.EXAMPLE
  ./scripts/test-prepush.ps1
  ./scripts/test-prepush.ps1 -Steps native-test -Optimize ReleaseFast
  ./scripts/test-prepush.ps1 -SkipLinux -AllowDirty
#>
[CmdletBinding()]
param(
    [string[]]$Steps = @('test', 'lang-test', 'native-test'),
    [switch]$AllowDirty,
    [switch]$SkipLinux,
    [switch]$SkipWindows,
    [ValidateSet('Debug', 'ReleaseSafe', 'ReleaseFast', 'ReleaseSmall')]
    [string]$Optimize = 'Debug'
)
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$PSNativeCommandUseErrorActionPreference = $false
if ($SkipLinux -and $SkipWindows) { throw '-SkipLinux と -SkipWindows は併用できません。' }
foreach ($s in $Steps) {
    if ($s -notmatch '^[a-z][a-z0-9-]*$') { throw "ステップの名前が正しくありません：$s" }
}
$dirty = git -C $repo status --porcelain
if ($LASTEXITCODE -ne 0) { throw 'git status が失敗しました。' }
if ($dirty) {
    if (-not $AllowDirty) { throw '作業ツリーに未コミットの変更があります。続けるには -AllowDirty を指定してください。' }
    Write-Warning '未コミットの変更があります。Windows は作業ツリー、Linux はコミット済み HEAD を試験します。'
}
$runId = (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N')
$logs = Join-Path $repo ".work/prepush/$runId"
New-Item -ItemType Directory -Path $logs -Force | Out-Null
$jobs = @()
try {
    if (-not $SkipLinux) { $jobs += Start-Job -ArgumentList $repo, $logs, $Optimize, $Steps -ScriptBlock {
        param($repo, $logs, $optimize, $selectedSteps)
        $ErrorActionPreference = 'Stop'
        $PSNativeCommandUseErrorActionPreference = $false
        $log = Join-Path $logs 'linux.log'
        try {
            & (Join-Path $repo 'scripts/test-linux.ps1') -Optimize $optimize -Steps $selectedSteps *> $log
            $code = 0
        }
        catch { $_ | Out-File $log -Append; $code = 1 }
        [pscustomobject]@{ Platform = 'Linux'; Code = $code; Log = $log }
    } }
    if (-not $SkipWindows) { $jobs += Start-Job -ArgumentList $repo, $logs, $Optimize, $Steps -ScriptBlock {
        param($repo, $logs, $optimize, $selectedSteps)
        $ErrorActionPreference = 'Stop'
        $PSNativeCommandUseErrorActionPreference = $false
        $log = Join-Path $logs 'windows.log'
        $code = 0
        $savedConsoleOutputEncoding = [Console]::OutputEncoding
        $savedOutputEncoding = $OutputEncoding
        try {
            # Start-Job does not inherit the parent's console encoding.
            [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
            $OutputEncoding = [System.Text.UTF8Encoding]::new($false)
            Set-Location $repo
            $steps = @(@{ Name = 'fmt'; Args = @('fmt', '--check', 'src', 'tools', 'tests', 'build.zig') })
            foreach ($name in $selectedSteps) {
                $zigArgs = if ($name -eq 'native-test') { @('build', $name, "-Doptimize=$optimize") } else { @('build', $name, '--summary', 'all') }
                $steps += @{ Name = $name; Args = $zigArgs }
            }
            foreach ($step in $steps) {
                $timer = [Diagnostics.Stopwatch]::StartNew()
                $rc = 1
                try {
                    $zigArgs = $step.Args
                    & zig @zigArgs *>> $log
                    $rc = $LASTEXITCODE
                }
                catch { $_ | Out-File $log -Append }
                "STEP $($step.Name) exit=$rc seconds=$([math]::Round($timer.Elapsed.TotalSeconds, 2))" | Out-File $log -Append
                if ($rc -ne 0) { $code = 1 }
            }
        }
        catch { $_ | Out-File $log -Append; $code = 1 }
        finally {
            [Console]::OutputEncoding = $savedConsoleOutputEncoding
            $OutputEncoding = $savedOutputEncoding
        }
        [pscustomobject]@{ Platform = 'Windows'; Code = $code; Log = $log }
    } }
    Write-Host "選択した環境の試験を開始しました。ログ：$logs"
    $failed = $false
    foreach ($job in $jobs) {
        $job | Wait-Job | Out-Null
        $result = Receive-Job $job -ErrorAction Continue
        if ($job.State -ne 'Completed' -or -not $result) {
            Write-Host "試験プロセスが失敗しました。ログ：$logs"
            $failed = $true
            continue
        }
        foreach ($r in $result) {
            $label = if ($r.Code -eq 0) { '成功' } else { '失敗'; $failed = $true }
            Write-Host "$($r.Platform)：$label（exit $($r.Code)）、ログ：$($r.Log)"
            if (Test-Path $r.Log) {
                Get-Content $r.Log | Where-Object { $_ -match '^STEP ' } | ForEach-Object { Write-Host "  $_" }
            }
        }
    }
    if ($failed) { exit 1 }
}
finally {
    # 開始途中で失敗しても、開始済みの試験を回収してから終了する。
    $jobs | Wait-Job | Out-Null
    $jobs | Remove-Job -Force
}
