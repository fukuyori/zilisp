# Testing on a Linux machine and the role of CI

[日本語](linux-test.ja.md)

GitHub's standard runners are slow for the native tests (`zig build native-test`). In the run on 2026-11-12, the native tests took 1 h 14 min on ubuntu, 2 h 04 min on windows, and 3 h 02 min on macOS. So the heavy tests are run on local machines before pushing, and CI does less.

## Who runs what

| Where | When | What |
|---|---|---|
| Windows and Linux (standard: `scripts/test-prepush.ps1`) | Before pushing | fmt, `zig build test`, `lang-test`, `native-test` |
| Linux machine (`scripts/test-linux.ps1`) | When testing Linux alone | fmt, `zig build test`, `lang-test`, `native-test` |
| CI (`test.yml`), push and pull request | Automatic | fmt, `test` and `lang-test` on the three OSes; no `native-test` |
| CI (`test.yml`), tags and manual runs | Called from `release.yml`, `workflow_dispatch` | All tests, including `native-test`, on the three OSes |

CI does not run for changes to documentation only (`docs/` and `*.md`). When a new push arrives on the same branch, the older run is cancelled (running tag runs are not cancelled; pending runs in the same group may be replaced by newer runs). To run the native tests on all three OSes, start `test` by hand from the Actions page on GitHub (`gh workflow run test.yml`).

## Setting up the Linux machine

- Install the Zig version given by `minimum_zig_version` in `build.zig.zon`.
- Clone the repository and install `flock` (util-linux). HEAD is pushed to `refs/zilisp-test/<full commit ID>` and tested in the fixed dedicated worktree `.work/linux-test`. The user working tree is never checked out or modified. An exclusive lock covers worktree creation and testing; concurrent runs wait. A dirty dedicated worktree causes failure. Caches are retained. While holding the lock, the script deletes other `refs/zilisp-test/*` refs, then deletes the current ref on exit before releasing the lock. Deletion failures produce warnings without changing the test result. A mismatch in the Git common directory, worktree path or HEAD after checkout prints expected and actual values to standard error and stops execution.
- Make it possible to connect from Windows with ssh using a key. The script uses Windows OpenSSH (`C:\Windows\System32\OpenSSH\ssh.exe`). It does not use the ssh that comes with Git for Windows, because that one looks for keys in a different place.

The `linux-test` branch created by older versions is no longer needed and may be deleted with `git branch -D linux-test`.

## Usage

The standard procedure before pushing is `test-prepush.ps1`.

The connection is given in environment variables so that it is not written in the public repository (putting them in the PowerShell profile is convenient).

```powershell
$env:ZILISP_LINUX_HOST = 'user@host'                 # ssh destination
$env:ZILISP_LINUX_REPO = '/home/user/path/to/zilisp' # absolute path of the repository on the Linux machine
```

```powershell
./scripts/test-prepush.ps1
```

## Parallel Windows and Linux tests

Run `./scripts/test-prepush.ps1` to start the selected platforms in separate processes. `-Optimize ReleaseFast` is also supported.

Before starting, it checks `git status --porcelain`. Uncommitted changes stop execution with a nonzero exit code without starting tests. Only `-AllowDirty` allows a warning and continued execution. `.work/` is ignored by `.gitignore`, so creating logs does not dirty the tree.

`-Steps` defaults to `test`, `lang-test` and `native-test`, with the same selection passed to both platforms. Validation matches `test-linux.ps1`: names start with a lowercase letter and contain only lowercase letters, digits and hyphens. fmt is always checked. `-SkipLinux` runs Windows alone; `-SkipWindows` runs Linux alone. Specifying both is an error and starts no tests.

```powershell
./scripts/test-prepush.ps1 -Steps test,lang-test -Optimize ReleaseFast
./scripts/test-prepush.ps1 -SkipLinux
./scripts/test-prepush.ps1 -SkipWindows
./scripts/test-prepush.ps1 -AllowDirty
```

 Logs are saved as `.work/prepush/<run ID>/windows.log` and `linux.log`. The final report shows results for each selected platform, per-step seconds and log paths. All started processes are awaited even if one fails; any failure gives a nonzero exit code. Steps not reached after a setup failure have no timing.

Linux tests committed HEAD; Windows tests the current working tree. Commit changes before running to test the same content, and do not edit during the run.

Both platforms use `STEP <name> exit=<n> seconds=<n>`.

## Testing Linux directly

Use `test-linux.ps1` to test Linux directly.

```powershell
./scripts/test-linux.ps1                                   # fmt, test, lang-test, native-test (Debug)
./scripts/test-linux.ps1 -Steps native-test -Optimize ReleaseFast
```

`test-linux.ps1` tests committed HEAD only. If the working tree has uncommitted changes, the script warns and tests HEAD. It prints the seconds taken by each step and in total. On failure, the exit code is not 0.
