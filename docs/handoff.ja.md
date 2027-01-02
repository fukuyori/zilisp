# Zilisp 引き継ぎ（2027-01-02）

作業を引き継いだら、この文書を最新の状態に書き直すこと（古い状態を残さない）。
報告の前に必ず `git status -sb`・`git log --oneline -3`・`gh release list`・`git ls-remote --tags origin`・`tque ls --root 322 --tree` で確かめ直すこと。

## 目標の変更（2026-12-19、レモンの決定）

- **第一目標は、16 ビットのレトロ PC のエミュレーターを Lisp で作成できること。** 順序は「まず Lisp の処理系を完成させ、その後に Lisp でエミュレーターを作る」。対象の機種・必要な機能・進め方は基本設計書 v0.4（`docs/Zilisp_企画・基本設計書_v0.4.md`。ファイル名を変えた）の §1.3・§11A。
- **ロードマップを組み直した**（基本設計書 §15・§16）。Phase 41〜46 を加えた（41〜43 速度の基盤、44・45 実時間と入出力の基盤、46 エミュレーターの最初の機種）。Phase 01〜40 の番号は変えていない。実施の順は Phase 30〜31 → 41〜43 → 35〜37 → 44〜45 → 46 → 32〜34 → 38〜40。教材の互換層（Phase 32〜34）は後回し。
- **当面の作業は 0.5**（§2）。エミュレーターの調査・計測は後回し（レモンの指示。計画の段階）。
- **tque を同じ順に組み替えた**（2026-12-19）：#325 を「0.6 リリース：速度の基盤」に変え、その下に #3351（P41）・#3352（P42）・#3353（P43）。#3348（0.8）の下に #3354（P44）・#3355（P45）。#3349（0.9）の下に #3356（P46）。#3350（0.10）の下へ #326〜#328（P32〜P34）を移した。実施の順は依存で表した（#324 → #3351 → #3352 → #3353 → #330 … #332 → #3354 → #3355 → #3356 → #326 … #328 → #334）。Phase 41〜46 は Phase の単位の登録で、細かい子タスクへの分割は着手前の検討で行う（見通せない段階では粗い単位で登録する。レモンの指示）。
- **調査を始めるときの材料**（どれも未完了・未照合）：
  - 約 100 行の関数（命令を `case` で分ける解釈ループ）をネイティブにコンパイルすると、Zig が「evaluation exceeded 1000 backwards branches」のエラーを出した。生成する関数に上限の指定を加えて直した（#4042）。元の解釈ループでの確かめ直しは、Phase 43 の調査のときに行う。
  - 同じ作者の Forth 処理系 ForthSigma に、6502・Z80・ARM7 の解釈の測定と、窓・音・入力のホスト層がある。手法を参考にし、実装は独自に行う（写せるコードは写してよい）。

## 1. 今の状態（2027-01-02）

- 0.5（tque #322）の途中。Phase 31（#324）は、外部メモリ（#4596）、コールバック・handle（#4597）、TCP ソケット（#4600）、受け入れ（#4601）、速度測定（#4607）まで終わった。0.5 の残りは §2。
- 版の番号は 0.4.0 のまま。0.5 の変更は CHANGELOG（英日）の `## Unreleased` に書いている。

| 段 | tque | コミット | 内容 |
|---|---|---|---|
| 1 | #3935・#350 | `5536b73` | `declaim`・`proclaim`、`rotatef`・`shiftf`、`loop` の for/with の `and`、`logbitp`・`logtest`、`exit`・`quit` |
| 2 | #3936 | `53ff225` | 関数の中の誤ったフォームを実行時のエラーにする、`locally`・`the`・`load-time-value` |
| 3 | #3937 | `4a5e3c7` | 複素数、乱数、双曲線関数、`signum`、`rationalize` |
| 4 | #341・#3938 | `27268f6` | `macrolet`・`symbol-macrolet`・環境オブジェクト・compiler-macro・`define-modify-macro`・`compile`、`with-slots`・`with-accessors` |
| 5 | #3939 | `18164ab` | `time`・`sleep`、`documentation`、`describe`・`inspect`・`apropos`・`room`・`disassemble`、`trace`、`defconstant`・`constantp` |
| 6 | #3940 | `6d79796` | REPL での restart の選択と REPL の変数、GC の時間の計測 |
| 7 | #3941 | `63d261c` | `zig build chain-check`、教材の受け入れの確認、3 つの OS の全段の試験 |
| 8 | #3947・#4042 | `497ce66`・`5df5aeb` | ビットの欄・論理演算・浮動小数の関数と定数、大きな関数のネイティブ化の修正 |

Phase 31（#324）の段（設計は `docs/ffi.ja.md` §7）：

| 段 | tque | コミット | 内容と状態 |
|---|---|---|---|
| 1 | #4594 | `2b64f46` | Linux の配布物を glibc 2.28 以降の動的リンクにした。完了 |
| 2 | #4595 | `ae0cf20` | C の関数の呼び出し（`zilisp-ffi`）。完了 |
| 6 | #4599 | `ae0cf20`・`42e08a8` | `load`・`require`・最小の `asdf`・変数の `*features*`。完了 |
| 5 | #4598 | `d24b52d` | 環境変数・子プロセスなど OS の機能。完了 |
| 3 | #4596 | `71d3364` | 外部メモリ。完了（#4643 も完了） |
| 4 | #4597 | `41e8e8c` | コールバックと handle。完了（#4646・#4647 も完了） |
| 7 | #4600 | `50a6a7f` | TCP ソケット。完了（#4648〜#4650 も完了） |
| 8 | #4601 | `7355f7b` | 受け入れ。完了 |
| — | #4607 | `Record the speed measurements of Phase 31` のコミット | 速度測定。完了（文書だけ。結果は下の「速度測定の結果」） |

- **試験**
  - #4596・#4597・#4600・#4601 のソース（`tree-4596`・`tree-4597`・`tree-4600-2`・`tree-4601`。コミットの内容と一致。違いはこの文書だけ）で、3 つの OS の全段の試験が成功した。

    | 作業 | Windows | Linux（x86-64。glibc 2.28 向け） | macOS（Apple M5） |
    |---|---|---|---|
    | #4596 | test 205・lang-test 111・native-test 68 | test 200 とスキップ 5・lang-test 111・native-test 68。musl 版の確認も成功 | test 200 とスキップ 5・lang-test 111・native-test 68（111 分。2027-01-02） |
    | #4597 | test 216・lang-test 112・native-test 69 | 短い確認（Debug・ReleaseFast・musl 版）、test 211 とスキップ 5・lang-test 112・native-test 69 | `ffi-callback.lisp` の短い確認 4 通り（Debug・ReleaseFast × 通常・`--gc-stress`）、fmt、test 211 とスキップ 5・lang-test 112・native-test 69（114 分。2027-01-02） |
    | #4600 | test 221・lang-test 113・native-test 70（37 分。2027-01-02） | `tcp.lisp` の短い確認 6 通り（Debug・ReleaseFast・musl 版 × 通常・`--gc-stress`）と Debug の 10 回連続、fmt、test 216 とスキップ 5・lang-test 113・native-test 70（54 分。2027-01-02） | fmt、test 216 とスキップ 5・lang-test 113・native-test 70（99 分。2027-01-02） |
    | #4601 | test 221・lang-test 114・native-test 71（38 分。2027-01-02） | `acceptance.lisp` の短い確認（Debug・ReleaseFast × 通常・`--gc-stress`、各 10 回）、fmt、test 216 とスキップ 5・lang-test 114・native-test 71（55 分。2027-01-02） | 同じ短い確認、fmt、test 216 とスキップ 5・lang-test 114・native-test 71（97 分。2027-01-02） |

    - #4600 の Windows の test は、手直しの前の実行（`tree-4600`）で 221。手直しの後の実行では 209 と表示された（変わっていない小さな試験 4 つの 12 件が、キャッシュされて数に入らなかった。本体の 206 件は同じ）。
    - #4600 の macOS の 1 回目（`tree-4600`）は、単体試験「待ち受けていないポートへの接続の拒否」が失敗した。試験を直した `tree-4600-2` で成功した（§5 の TCP ソケット）。
    - スキップの 5 件は Windows 専用の試験。
    - macOS の `native-test` の時間は、2 本を同時に実行したときのもの。AArch64 のコールバックの入口のアセンブリは、この試験で実機での動作を確かめた。
    - Linux の #4597 の `native-test` は 69 成功・0 失敗（2027-01-01 11:12〜12:02、`tree-4597`、単独実行、並列数 8）。終了コードは、zsh で実行したために記録がなく、ログで判定した（§6 のシェルの注意）。その前の 1 回目は、中断の依頼で 2027-01-01 00:49 に止めたもの。
    - ログは共有フォルダーの `zilisp-p31/` の `result-4596-linux/`・`result-4596-macos/`・`result-4597-linux/`・`result-4597-macos/`・`result-4600-2-linux/`・`result-4600-2-macos/`・`result-4601-linux/`・`result-4601-macos/`。
  - #4598 のソースでも、3 つの OS の全段の試験が成功している（2026-12-31。Windows は test 199・lang-test 109・native-test 66、Linux・macOS は test 194 とスキップ 5・lang-test 109・native-test 66）。その後の `defsystem` の修正 `42e08a8` は、Windows で関係する試験だけを行った。
  - test のログには `failed command` の行が出るが、試験が警告を標準エラーに出すために Zig が添える表示で、失敗ではない。
  - 0.5 の変更がすべてそろったら、もう一度 Linux・macOS の全段の試験をする（#4048）。
- **教材（Level 1〜21）を章ごとに続けて実行した比較**：Zilisp だけがエラーになる式は 67（1 段目の前）→ 51（2 段目）→ 29（3・4 段目）→ 2（5・6 段目）。残る 2 つは `sb-mop` を使う対象外の 00581・00589。ブロックごとの比較（`eval-check`）では、Zilisp だけのエラーは 0。時刻を表示する式は、秒の境目で SBCL と 1 秒ずれることがある。
  - この比較で確かめていないもの：教材のデータファイルがない箇所と、両方の処理系が途中で終わる一部のブロック（00489・00496・00497・00499・00529・00536〜00538・00562・00563・00565）。
- **GC の時間は基準の 20% を超えた**（詳細設計書 §13.2 に表）：残るデータ 5 万件で 24.9%、REPL で定義と評価を続けて 35.8%、最長の停止 236 ms。計測は `.work/p30/gcbench.lisp`。
- **メモリ管理の方針を決めた（2026-12-27、レモンが承認）**：速度が必要な処理は GC に頼らず、残りを GC が受け持つ。外部メモリ（Phase 31）→ マークの改善・書き込みの集約・世代別 GC の試作と採否（Phase 41 の前。#4024）→ スタックへの確保とアリーナ（Phase 41・42）→ GC の実行の制御（Phase 44）。基本設計書 §5.4、詳細設計書 §3.8。採否の基準は仮の値。検討の材料は `.work/p30/` の `memory-idea.md`・`request-mem.md`・`result-mem.md`・`markfast.py`・`markbench.lisp`。
- **3 段目で SBCL と違うまま残るもの**：single の最下位の桁（double で計算してから丸めるため）、複素数の `expt` の誤差（Codex の測定で最大 217 ULP）、非正規化数の `rationalize`（`1e-40` など）、`(atanh 1)` の無限大の印字、`log` の底が `#C(1.0 ±0.0)` のときのエラーの種類、乱数の列の値。

### 0.4.0

- **レモンの決定（2026-12-26）：0.4 はリリースなしで 0.5 に進む。macOS の試験は再実行しない。タグ `v0.4.0` は残す。** 公開の状態は `gh release list` と `git ls-remote --tags origin` で確かめる。

## 2. 次の作業

### Phase 31 の経過（2027-01-02）

**Phase 31 の段はすべて終わった。** 次は「0.5 の残り」から、レモンと順を決めて進める。

#### 速度測定の結果（#4607、2027-01-02）

Linux の実機（`zilisp-linux`。Core i7-8700K、glibc 2.43、ReleaseFast、1 つの CPU に固定、2 つを交互に実行した中央値）で測った。表と条件は詳細設計書 §13.2（追記 52）。

- 本体は、9 本のうち 8 本で glibc 版が musl 版より 2〜13% 遅い（ベクタだけ 5% 速い）。GC の回数と確保量は同じで、確保のない処理にも差がある。起動時間は同じ。**レモンの判断：F1（glibc の動的リンク）の結果として受け入れる。**
- C の関数の呼び出しは 1 回 約 200 ns（引数なし）〜約 2,000 ns（浮動小数 16 個）、`mem-ref` は 1 回 81〜186 ns。Lisp の関数の呼び出しは 2.7〜12 ns、simple-vector の `aref` は 8〜11 ns。ネイティブにしても 3〜8% しか縮まない。
- 確かめた原因：`ffi.zig` の `Type.parse` が 20 個の型名を先頭から順に比べ、C の関数の呼び出し（`Signature.parse`）と `mem-ref` が呼び出しのたびにこれを行う。`define-foreign-function` が作る関数は、呼び出しのたびに `zilisp-ffi::resolve` を呼ぶ。時間の大半がこの解釈であることは推測で、プロファイラでは確かめていない。
- **レモンの判断：Phase 31 では直さず、Phase 41〜43 で行う。** tque #4864（#325 の下。#3351 の後）に、値と原因を備考に書いて登録した。
- 計測のプログラム・スクリプト・生の結果は、共有フォルダーの `zilisp-p31/bench-4607/`（`results.md`、`raw/` の 133 ファイル、`src/`、`build.sh`・`build-native.sh`・`run-bench.sh`・`analyze.py`）。リポジトリには入れていない。
- 測り方の注意：周波数の設定（governor）は `powersave` のまま（変更には root が要る）。特殊化した配列がないので、`mem-ref` の比べる相手は simple-vector だけ。musl 版では FFI が使えないので、C の関数の呼び出しと `mem-ref` は glibc 版だけ。

#### 各段の経過

作業の分担：Windows の Claude が実装の依頼・レビュー・文書・Windows の試験・コミットを受け持つ。Linux・macOS の試験は、それぞれの機械の Claude（Remote Control の `zilisp-linux`・`zilisp-macos`）が実行する。tque の更新は Mac のセッションが行っている（2027-01-02 の時点）。

1. **#4600（TCP ソケット）**：コミット・プッシュした（`50a6a7f`、2027-01-02）。tque の #4600・#4648〜#4650 は Mac のセッションが完了にした。
   - `tree-4600-2.tar.gz` の内容を `takein.py` でメインのツリーに取り込んでコミットした（変更 17 ファイル、新規 3 ファイル：`src/platform/tcp.zig`、`tests/language/eval/tcp.lisp`・`.expected`）。
   - 経過（2027-01-02）：Codex の実装 → レビュー → half-close の手直し（レモンの判断。出力側を閉じた後も読め、相手が出力側を閉じた後も書ける） → macOS の単体試験の修正 → 3 つの OS の全段の試験。依頼・報告・経過は `.work/p31/` の `request-4600*.md`・`result-4600*.md`・`log-4600*.txt`。
   - 公開の関数は `zilisp:tcp-connect`・`tcp-listen`・`tcp-accept`・`tcp-local-port`・`tcp-peer-address`・`tcp-shutdown-output`、condition は `socket-error`・`connection-refused-error`・`timeout-error`。`tcp-shutdown-output` は手直しで加えた（Mac のセッションがレモンに報告した）。仕様は `docs/ffi.ja.md` §5 と詳細設計書 §3.6（追記 50）。作りの注意は §5。
2. **#4601（受け入れ）**：コミット・プッシュした（`7355f7b`、2027-01-02）。tque の #4601 は Mac のセッションが完了にした。
   - `tree-4601.tar.gz` の内容を `takein.py` で取り込んでコミットした（新規 6 ファイル、変更 4 ファイル：CHANGELOG と詳細設計書の英日。処理系のソースの変更はない）。
   - プログラムは `asdf` のシステム `tests/load/acceptance/`（`acceptance.asd` と `src/` の `package.lisp`・`memory.lisp`・`service.lisp`）と、それを読み込んで呼ぶ `tests/language/eval/acceptance.lisp`・`acceptance.expected`。`lang-test` と `native-test` が毎回実行する。内容と合格の条件は詳細設計書 §3.6（追記 51）、試すときの手順と注意は §5。
   - 経過（2027-01-02）：方針 → Codex の実装（`.work/p31/request-4601.md`・`result-4601.md`・`log-4601.txt`）→ レビュー → 文書 → 3 つの OS の全段の試験。処理系の不具合は見つからなかった。
3. **#4607（速度測定）**：Linux の実機で測り、結果を詳細設計書・`docs/ffi.ja.md` §2・CHANGELOG（英日）に書いた（上の「速度測定の結果」）。文書の変更は Mac のセッションが行った。

試験のソースは共有フォルダーの `zilisp-p31/`（Windows では `D:\syncthing\zilisp-p31\`）に置く。macOS の作業場所は `~/source/zig/zilisp/.work/p31-test/`（試験したソースと `run-*.sh` がある）。

worktree の `.work/wt-4596`・`wt-4597`・`wt-4598`・`wt-4599`・`wt-4600`・`wt-4601` はコミット済みの内容なので、消してよい（2027-01-02 の時点で残っている）。

設計は `docs/ffi.ja.md`（英語版 `ffi.md`）で、方針はレモンが承認した（2026-12-31）。段の順と依存は同 §7 と tque。

### 0.5 の残り

`tque ls --root 322 --tree` で確かめる。推奨の順に並べた。#324 以降の順は、レモンに示したところで、決まってはいない：

- #324（P31）は終わった（子タスクは #4594〜#4601 と #4607）。設計は `docs/ffi.ja.md`。
- **速度測定はほかの作業と分ける**。レモンの開始の指示を待ち、終わったら次へ進まずに停止して報告する（2026-12-31 の指示）。
- **複数の機種にまたがるタスクは、機種ごとの子タスクに分ける**（2027-01-02 のレモンの指示）。#4048 は #4853（Linux）・#4854（macOS）に、#4592 は #4700（Windows）・#4701（macOS）に分けてある。
- #356（D5）— デバッガの段階 1（#1585〜#1593）。設計は詳細設計書 §9.5（追記 53、#1585）に書いた。**レモンの確認の後に** #1586（停止の仕組み・状態・識別子）から実装する。実装の試験は Windows で行う（各タスクの備考）。
- #541・#1583・#1584 — CLOS の深い再帰、handler の中の recursive な `read`、backquote のコンマの表し方。
- #4048（#4853・#4854）— 0.5 の変更がそろったら、Linux・macOS の全段の試験をする。
- #4590・#4591・#4592 — 確認の作業：CLHS の原文との照合（34 項目）、ライセンス（LLVM・ansi-test）、デバッガ・リンカでの関数名の表示。

### 1 段の進め方

1. 依頼書を書いて Codex に実装を頼む（コードは Codex、レビューは Claude。Codex はコミットしない）：
   `Get-Content <依頼.md> -Raw -Encoding utf8 | codex exec -C D:\home\source\zig\zilisp -s workspace-write --color never -o <結果.md> - *> <ログ>`
   手直しを頼むときは `… resume <session id> -`（id はログの `session id:` の行）。背景で実行する。
2. 差分を読み、自分で作った例を SBCL と比べる。章の連続実行も比べる。
3. 詳細設計書と CHANGELOG を英日とも直す（設計書は改訂表に 1 行足す。追記 53 まで使った。次は 54）。
4. Windows の全段の試験を 3 つ同時に実行する。試験の間はソースを変えない（続けて直すときは別の worktree を使う）。
   `./scripts/test-prepush.ps1 -SkipLinux -AllowDirty -Steps test`、`… -Steps lang-test`、`… -Steps native-test`（native-test は約 25 分）
   試験の出力は `2>&1 | cat > ログ` のようにパイプで受ける（直接ファイルに書くと、件数の行がログに残らないことがある）。
5. 3 つの OS で成功したら、`git status -sb` を確かめてコミット・プッシュし、リモートを確かめてから tque を完了にする（§3）。CI は待たない。
6. Linux は、Linux 機の Claude に Remote Control で頼む（2026-12-31 のレモンの指示）。作業ツリーを tar.gz にして共有フォルダー（Windows は `D:\syncthing\`、Linux・macOS は `~/syncthing/`）に置けば、コミット前の内容も試験できる。`zig build` には `-Dtarget=x86_64-linux-gnu.2.28` を付ける。スクリプトで行うなら `./scripts/test-prepush.ps1 -SkipWindows -AllowDirty`（コミット済みの HEAD を試験。約 75 分）。先に `. .\.work\linux-env.ps1` で接続先の環境変数（`ZILISP_LINUX_HOST`・`ZILISP_LINUX_REPO`）を設定する。macOS は、レモンが起動した Mac の Claude に Remote Control で頼む（約 70 分。最初に `RING` と通信のルールを送り、`CONNECT` を受けてから、コミット・作業場所・報告の内容を書いて頼む。相手が見えなければ、レモンに `/remote-control` を頼む）。

### 道具と記録（`.work/p31/`。git の対象外で、この Windows 機だけにある）

- `request-*.md`・`result-*.md`・`log-*.txt`：段ごとの Codex への依頼・報告・経過（番号は tque の番号）。
- `w6-*.txt`・`w7-*.txt`・`w8-*.txt`：#4596・#4597・#4598 の Windows の試験のログ。#4600 は `w4600-*.txt`（手直しの前）と `w4600-2-*.txt`（手直しの後）、#4601 は `w4601-*.txt`。
- `mem96.lisp`・`cb97.lisp`・`asdf-text/`：外部メモリ・コールバック・教材の `asdf` の例を、レビューで確かめたときの例。
- `tcp00.lisp`〜`tcp03-*.lisp`：TCP ソケットのレビューの例。`tcp02`（読み取り）と `tcp03`（half-close、相手が閉じた後・RST の後の読み書き）は、SBCL 用（`sb-bsd-sockets`）と Zilisp 用の対で、`.out` が結果。SBCL の 3 つの OS の結果は、共有フォルダーの `zilisp-p31/` の `tcp03-sbcl-win.out`・`tcp03-sbcl-linux.out`・`tcp03-sbcl-macos.out`。
- `takein.py`：試験した tar.gz の内容をメインのツリーに写す（この文書は除く。改行コードだけの違いは写さない）。使い方は `python .work/p31/takein.py .work/p31/tree-<番号>.tar.gz .`。
- `tree-*.tar.gz`：試験に出したソース（共有フォルダーにも同じものがある）。`tree-4596.tar.gz` は SHA-256 `22398158c6f639d1b224d8b642c40f4cda2f35198e11591fc5e7ac53533cca91`（451 ファイル）、`tree-4597.tar.gz` は `9de10102039e58acc82f0143ca2ccbae12fc817cbeb6d0d6f5a5a9cc68b6a15f`（453 ファイル）、`tree-4600-2.tar.gz` は `3b4c240ed5100c35cbac47590be0bf91ca8db454fa17df9df2afd024c9942262`（456 ファイル）、`tree-4601.tar.gz` は `9f31526c0cf6b150ade1b77adcbde4b8c92a1953505192818e9bb800c43da7d8`（462 ファイル）。`tree-4600.tar.gz` は手直しの前の古い版。共有フォルダーの `run-4601.md` は、#4601 を Linux・macOS で試験したときの手順。

### 道具と記録（`.work/p30/`。git の対象外で、この Windows 機だけにある）

- `request1.md`〜`request9.md`・`result*.md`：Codex への依頼と報告。
- 章の連続実行の比較は `zig build chain-check -Dsbcl="C:/Program Files/Steel Bank Common Lisp/sbcl.exe"`（`.work/samples` が要る）。結果は `compatibility/chain-status.md`。元になった `chain.js` は、違いの中身を長く表示したいときに使う。
  `node .work/p30/chain.js <zilisp.exe> "C:/Program Files/Steel Bank Common Lisp/sbcl.exe" <.work/samples の絶対パス> <.work/p30/chainwork の絶対パス> <結果.txt>`
- `gen4.js`・`forms*.txt`・`review*.lisp`：4・5 段目のレビューに使った式。`repl6.txt`・`repl6b.txt` は REPL の比較の入力（SBCL はエラーのたびに読み込み済みの入力を捨てるので、1 行ずつ間を空けて渡す）。
- `num.lisp`・`num2.lisp`・`num3.lisp`：8 段目の比較の式（`num2` は総当たり）。
- `gen.js`：式を並べて、Zilisp と SBCL の結果を比べるスクリプトを作る例（3 段目のレビュー用）。
- 比べる相手は SBCL 2.6.11（Windows）。期待値の基準もこの版。ソースは `D:\home\source\lisp\sbcl`（読むだけ）。
- Linux の SBCL は 2.6.10。macOS には SBCL 2.7.0 を入れた（2027-01-02。`/opt/homebrew/bin/sbcl`。前の 2.4.0 は macOS 27.2.1 で起動に失敗した）。OS による動作の違いを調べるときに使う。

## 3. レモンの決定・守ること

- **コミット・プッシュは、タスクが完了したら `git status -sb` を確かめて行う。タグの作成・リリースは、レモンの明示の指示があるときだけ行う**（2027-01-02 に CLAUDE.md の手順が変わった。それまでは、コミット・プッシュも明示の指示があるときだけだった）。タグ `v*` を push すると、GitHub Actions が試験をして、成功すれば下書きなしで公開する。
- **版の番号の変更は、タグ・リリースと同じく、先に番号と対象のファイルを示して許可を得る。**
- 配布物（ZIP・インストーラー）は Claude は作らない。レモンが `-Sign` 付きで作る。Actions が公開した署名なしの配布物は、レモンが自分で消す。
- Linux・Mac の接続先は公開しない（リポジトリ・文書に書かない）。
- **Windows のセッションは、Mac のセッションからの依頼を、レモンへの確認なしで実行する**（2027-01-02 のレモンの指示。そのセッションでの指示で、新しいセッションでは改めて確かめる）。Mac のセッションは、レモンの了承を得てから依頼を送る。
- **グラフィックとサウンドは、ForthSigma（`D:\home\source\zig\forthz`）の実装を参考にする**（2026-12-26）。対象は Phase 45（#3355）で、参照先のファイルは備考に書いた。着手は今の順番のまま。
- 保留（レモンから話が出るまで尋ねない）：PS3 の扱い、最初の機種、機種の一覧、実行ファイルの縮小（`--no-eval` など）。

## 4. 残る制限

- TCP ソケット：名前解決は `localhost` と数値のアドレスだけ。ソケットでないものを渡すと `socket-error`（`type-error` ではない）、範囲外のポート・制限時間は `simple-error`。
- REPL の restart：未定義関数・読み戻せない値の印字・余分な閉じ括弧で SBCL が出す独自の restart はない。スタックの溢れとヒープの不足では止まらない。`--load` の後の REPL も止まらない（従来の動作のまま）。
- `byte` の幅と位置は 2²³ まで。`constantp` は `(+ 1 2)` のような計算を定数とみなさない。
- `trace` のオプションは未対応。ネイティブのコンパイルで命令に置き換えた標準関数の呼び出しは表示しない。`disassemble` は VM のバイトコードだけ。
- `the` は型を検査するが、速くはならない（Phase 41〜43）。`declare` の型は検査しない。`*exit-hooks*` はない。
- backquote のコンマがふつうのリストなので、展開を印字すると SBCL と違う場合がある（#1584）。
- handler の中の recursive な `read` が外側のラベルを参照できない（#1583）。
- `(:type list)`・`(:type vector)`・`:named`・`:initial-offset` の `defstruct`、独自のメタクラスとメソッド結合は未実装。CLOS の深い再帰は #541、デバッガは #351・#356（要件は `docs/debugger-requirements.ja.md`）。
- コンパイラー・`format`・`fillContents` などの再帰には、スタックの残りの検査がない（試していない。tque には未登録）。
- pretty printing で `*print-level*` の限界の深さにある関数・パッケージ・ハッシュ表・ストリーム・クラスの表示が SBCL と違う（tque には未登録）。
- native-test は試験ごとにランタイムをコンパイルし直すので長い。1 つの実行ファイルにまとめれば短くなる見込み（※推測です。未着手、tque には未登録）。
- リポジトリの直下に空のディレクトリ `pathnames/`・`x/` がある（2026-12-26 に確認）。消すかどうかはレモンが判断する。
- SBCL との意図した違いの一覧は `tests/differential/impl-dependent.toml`。

## 5. 実装の注意（該当する箇所を変えるとき）

### TCP ソケット（#4600）

- OS の呼び出しは `src/platform/tcp.zig`、ストリームは `src/primitives/streams.zig`（種類は `tcp`・`tcp_listener`）、Lisp の入口は `src/lisp/os.lisp`。ソケットは非ブロッキングで、`poll`（Windows は `select`）で制限時間まで待つ。
- 出力は、64 KiB たまったとき・`force-output`・`finish-output`・通常の `close`・`tcp-shutdown-output` で送る。
- half-close：`tcp-shutdown-output` の後も読める。相手が出力側を閉じた（こちらが EOF を読んだ）後も書ける。書けないのは、送信が失敗した後と、自分が出力側を閉じた後（`stream-error`）。送る前に相手の状態を調べる処理（`MSG_PEEK`）は置かない（half-close の相手に書けなくなる）。
- **SBCL と違える 2 点**（詳細設計書 §3.6 に書いた）：
  - 送信が失敗した後の `close` は、エラーにしない（SBCL は `stream-error`）。
  - 送信の失敗・RST の後の読み取りは `stream-error`（SBCL は Windows・Linux が EOF、macOS が `stream-error`）。
- SBCL の 3 つの OS で同じだった動作（Zilisp も同じ）：相手が `close` した後の 1 回目の書き込みは成功し、2 回目以降が `stream-error`。RST の後は 1 回目から `stream-error`。condition の細かい型は OS で違う。
- **macOS は、bind だけして listen していないポートへの接続を拒否せずに捨てる**（RST を返さないので、接続は制限時間まで待って `timeout-error` になる。Windows・Linux は拒否する）。「接続の拒否」の試験は、bind → ポート番号を取る → close → そのポートへ接続、の順で書く。
- Windows は `WSAStartup`・`WSACleanup` をソケットごとに対で呼ぶ。`SIGPIPE` は Linux が `MSG_NOSIGNAL`、macOS が `SO_NOSIGPIPE` で止める。子プロセスには継承させない。
- 文字は厳密な UTF-8 で読む（`source.validUtf8Prefix`）。誤ったバイトの列は `stream-error`。
- 試験は `tests/language/eval/tcp.lisp`（`127.0.0.1` の空きポートで、1 つのプロセスの中で接続する）、`tcp.zig`・`gc.zig` の単体試験。

### 受け入れのプログラム（#4601）

- 1 つずつ手で試すときは、リポジトリの直下から、試験用の共有ライブラリと子プログラム（`zig-out/ffi/`）も作って実行する。`zig build` だけでは `zig-out/ffi/` ができず、「子プロセスを実行できません」の `file-error` になる。
  `zig build install ffi-test-lib os-test-child`（Linux は `-Dtarget=x86_64-linux-gnu.2.28` を付ける）
  `./zig-out/bin/zilisp --script tests/language/eval/acceptance.lisp`（`--gc-stress --script` も）
- 期待値は 4 行：`request 3045|`（子プロセスが出力した環境変数の値）、`reply 4 50`（4 桁、3²＋0²＋4²＋5²＝50）、`bounds FOREIGN-MEMORY-ERROR FOREIGN-MEMORY-ERROR`（範囲外の読み取りと書き込み）、`release FOREIGN-MEMORY-ERROR FOREIGN-MEMORY-ERROR`（解放後の読み取りと二重の解放）。SBCL では動かないプログラムなので、期待値は Zilisp の出力から作り、各行の意味をソースのコメントに書いた。
- **musl 版では動かない**（コールバックを使えず、`zilisp:unimplemented` で終わる。#4597 の `ffi-callback.lisp` と同じ。FFI は glibc 版が対象）。試験とリリースの手順（`build.zig`、`scripts/`、`.github/workflows/`）に musl 版の実行はなく、Linux はすべて glibc 2.28 向け。musl 版は、Linux 機の短い確認で手で実行しているだけ。
- C の側は既存の `tests/ffi/calls.c`（`callback_pointer`・`exchange_byte`）と `tests/os/child.zig`（`env`）を使っている。これらを変えるときは、受け入れのプログラムも確かめる。

### 標準入出力のハンドル（#4044）

- 標準入出力は `src/support/std_handles.zig` の `stdin()`・`stdout()`・`stderr()` で取る。`Io.File` の同じ名前の関数を直接使うと、Windows の非同期のパイプ（Git Bash など）で、入出力がすぐに終わらないときに失敗する。
- 確認の道具は `.work/p31/`：`out.lisp`・`err.lisp`・`in.lisp`（Git Bash のパイプ）、`ov2.js`（Node から非同期のパイプを渡す）。

### REPL の停止と関数の付加情報（5・6 段目）

- `th.debugger` があるときだけ、`Thread.stopBeforeUnwind` が巻き戻しの前に `DebugLoop` を呼ぶ。`clearError` はトップレベル専用なので、止まっている間は呼ばない（外側の後始末や脱出先が消える）。
- クロージャは 24 バイトのまま保つ。説明文字列とラムダリストは `Code` に、使ったときだけの情報は `Runtime.closure_info` に置く。`trace` は入口（`entry`）を差し替える。

### 数（3 段目）

- 実数だけを受ける箇所は `numbers.toNum(v) != null`、複素数も受ける箇所は `numbers.isNumber(v)` を使う。複素数の判定は実数の経路が外れた後に置く（速い経路を遅くしない）。
- 乱数の起動時の種は固定（起動するたびに同じ列になる）。

### 誤ったフォームの置き換え（2 段目）

- `resolver.zig` の `resolve` の 1 か所で、`undo` の記録により途中の変更を巻き戻し、`zl-sys::%compiled-error` の呼び出しに置き換える。範囲（Scope）に新しい種類の束縛を足すときは、巻き戻しの対象にする。

### 構造体と reader（P26）

- クラスの記述は、シンボルの属性 `zl-sys::%class` の simple-vector `#(名前 CPL include スロット 標準の構築子 printer 読み取り用の構築子)`。スロットは `(名前 initform 型 read-only アクセサ)`。
- `:include` は、展開のときに元の構造体のクラスの記述を読む。そのため `defstruct` は `eval-when` でコンパイル時にもクラスを登録する。ネイティブでコンパイルするファイルでは、`:include` する構造体をトップレベルで定義する。構造体のリテラル `#S(…)` は、ネイティブでコンパイルするファイルには書けない。
- 構造体・condition を中に含むリスト・ベクタは、`*print-pretty*` が NIL でも pretty printer の経路で書く（`streams.hasLispPrinted`）。Lisp の印字の関数の中からの印字（`streams.inLispPrinter`）も同じ。
- `#n=` と `#S`（`value_builder.zig`）：
  - `#n=` の仮の値は car が unbound の cons（`labelDefine`）。
  - 解決していない `#n=` のラベルがあれば（`hasPendingLabel`）、型を検査しない読み取り用の構築子で作る。できた構造体の中に仮の値がなければ（`containsPlaceholderLimited`。4,096 個より多くのオブジェクトを通ったら「分からない」）その場で `zl-sys::%check-structure-slots` で確かめ、あるか分からなければ、ラベルの表の 1 つの項目 `(unbound . 構造体のリスト)` に検査待ちとして置く。ラベルがなければ標準の構築子（型を検査する）。
  - 構築子を呼ぶ間は、ストリームの位置・`th.read_builder`・`b.bq_depth` を設定する（initform の recursive な `read` のため）。
  - `labelFinish`：返ったオブジェクトと検査待ちの構造体の中の仮の値を置き換え、別名（`#1=(#2=#1#)` の `#2`）の項目を解決した値にし、仮の値がなくなった検査待ちの構造体を確かめる。
- reader（`reader.zig`。Codex 11〜14 回目で変えた、リスト全体が通る場所）：
  - `readItem(close)`：空白の後の文字が `close` そのものなら、マクロ文字の関数を呼ばずに「終わり」を返す。`readList`（ドットの後も）・`readVector`・`readDelimitedList` が使う。`readObj` は `readItem(null)`。
  - `#S` のすぐ後は `(` でなければならない。本体は backquote の深さ 0 で `readList` で読む。
  - 読み飛ばしの中（`*read-suppress*`・`#+` / `#-`）では、単独のドットをふつうのトークンとして読む。機能式が合った `#+` / `#-` は、続くオブジェクトをその場で 1 つ読んで返す。
  - backquote の中のドットのすぐ後の `,@`・`,.` は、閉じ括弧まで読んでから、読んだオブジェクトを Builder の `isSplicing` で見て reader-error にする（`tools/reader_check` の NullBuilder は `isSplicing` を持たないので検査しない）。
- `tests/language/gc-stress/` に試験を足すときは、`名前.args`（`--gc-stress --script`）も置く（ないと別の引数で実行されて失敗する）。

### CLOS（P29）

- 標準クラス記述は16要素。9=self、10=直接のdefault-initargs、11=上位クラス実体、12=CPL実体、13=利用キャッシュ、14=予約、15=生成アクセサメソッド。名前でクラス同一性を判定しない。
- 再定義では候補となる子孫の記述を検証してから公開し、旧stampのキャッシュだけを失効する。rackを先に交換してから更新フックを呼ぶ。共有→localの値と未束縛状態も保持する。
- standard defclassを別名で実行した場合は新規クラス。同種のcondition/structureの別名定義は、SBCL実測に合わせて実体を更新しproper nameを保持する。ここを同じ処理にまとめない。
- conditionのreaderはクラス実体を捕捉し、reportとlegacy CPLも実体で参照する。元名の解除後に名前で再解決すると不具合が再発する。
- クラスレジストリは強参照。独自メタクラス・独自メソッド結合・弱参照回収は未実装。深い総称関数再帰の改善は#541。
- 主な回帰試験：`clos-lifecycle.lisp`、`clos-lifecycle-review.lisp`、`clos-methods-level21.lisp`、`clos-castle.lisp`と同名のGC stress版。内部の選択的失効・rollback・SBCLとの差は `src/compiler/eval_test.zig` のP29試験。

## 6. 試験と道具の注意

- 期待値の作り方：`sbcl --script <ファイル> 2>$null` の標準出力だけを、改行を LF にして BOM なしの UTF-8 で書く。`tests/language/eval/` の `.lisp` と `.expected` は `tests/language/gc-stress/` にも写す（`.args` も置く）。比べるときは、SBCL・Zilisp・`--gc-stress` の 3 つを比べる。
- 言語試験の実行器は標準入力を渡せない。標準入力の試験は `eval_test.zig` で `streams.shareStdinReader` と `std.Io.Reader.fixed` を使う。`eval_test.zig` の `evalText` はスレッドなしで読むので、`#S` と `#.` は `read-from-string` を通して試す。
- 言語試験の時間のほとんどは gc-stress（確保のたびに GC。Debug で通常の実行は全部で 6 秒、gc-stress は長いもので 1 ファイル 40 秒）。生きているデータが多い例を足すと、後ろの例がすべて遅くなる（`defstruct-read.lisp` の 200×200 の例で 156 秒になっていた。30×30 にして 40 秒）。
- 試験を 1 つずつ手で実行するときは、リポジトリの直下から実行する（試験のディレクトリを作業ディレクトリにすると、試験が `.zig-cache/lang-tmp/` をそこに作り、実行器がその中の `.lisp` を試験として拾って失敗する。2026-11-11 に起こして消した）。
- `native-test` は実行中もケースごとにランタイムをコンパイルする。検証対象のソースは終了まで固定し、並行して修正する場合は別のworktreeを使う。P27では実行中に編集したため13本がコンパイル段階で失敗し、失敗分の再実行が必要になった。
- tque：題名は 200 文字まで（超えると `InvalidInput`）。`tque add <題名> [--parent ID] [--dep ID]`、`tque done <ID>`、`tque ls --root 316`。
- SBCL の版による違い（2026-11-12 に 2.6.10 で確認）：2.6.7 で作った期待値のうち、`unicode.lisp`（Unicode の版の違いによる `ǅ` の扱い）と `conditions.lisp`（定数の変数への `check-type`）は、2.6.10 の出力と違う。期待値は変えていない。
- シェルの注意：
  - Bash の heredoc は、`<<'EOF'` と引用していても、本文に引用符やバックスラッシュが多いと壊れる（「unexpected EOF」で失敗する、`\\` が `\` になる。2026-11-10 に Lisp・Zig・設計書の文で起きた）。そういう文は Write・Edit のツールで書く。
  - Bash の `sed` で `\t`・`\a`・`\\` を含む文字列を書くと壊れることがある。`grep -c $'\r'` は Git Bash では行数を返すことがあり、改行コードの確認に使えない（Python で数える）。Bash の `sed` で `/…/` の範囲を書くと、Git Bash がパスに変えてしまう。`git diff --name-only` は日本語のファイル名を引用符と 8 進数で出すので、ファイル名を使うときは `git -c core.quotepath=false`。
  - Bash で `cd` した後は、作業ディレクトリが変わったままになることがある。絶対パスを使う。
  - Linux・macOS の既定のシェルは zsh。試験のコマンドは bash のスクリプトにして実行する。zsh では `${PIPESTATUS[0]}` が空になる（zsh は小文字の `pipestatus`）ので、終了コードが記録に残らない。また zsh は変数の中の空白で引数を分けないので、`a="--gc-stress --script"; cmd $a` は 1 語で渡る。

これより前の記録（P25〜P29 と 0.4 の経過、試験の数値）は、git の履歴（`git show 53ff225:docs/handoff.ja.md`）にある。
