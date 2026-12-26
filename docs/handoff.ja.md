# Zilisp 引き継ぎ（2026-12-01。2026-12-19 に目標の変更を追記）

## 目標の変更（2026-12-19、レモンの決定。最初に読む）

- **第一目標は、16 ビットのレトロ PC のエミュレーターを Lisp で作成できること。** 順序は「まず Lisp の処理系を完成させ、その後に Lisp でエミュレーターを作る」。対象の機種・必要な機能・進め方は基本設計書 v0.4（`docs/Zilisp_企画・基本設計書_v0.4.md`。ファイル名を変えた）の §1.3・§11A。
- **ロードマップを組み直した**（基本設計書 §15・§16）。Phase 41〜46 を加えた（41〜43 速度の基盤、44・45 実時間と入出力の基盤、46 エミュレーターの最初の機種）。Phase 01〜40 の番号は変えていない。実施の順は Phase 30〜31 → 41〜43 → 35〜37 → 44〜45 → 46 → 32〜34 → 38〜40。教材の互換層（Phase 32〜34）は後回し。
- **当面の作業は変わらない**：0.4 の残り（§3）、その後に 0.5。エミュレーターの調査・計測は後回し（レモンの指示。計画の段階）。
- **tque を同じ順に組み替えた**（2026-12-19）：#325 を「0.6 リリース：速度の基盤」に変え、その下に #3351（P41）・#3352（P42）・#3353（P43）。#3348（0.8）の下に #3354（P44）・#3355（P45）。#3349（0.9）の下に #3356（P46）。#3350（0.10）の下へ #326〜#328（P32〜P34）を移した。実施の順は依存で表した（#324 → #3351 → #3352 → #3353 → #330 … #332 → #3354 → #3355 → #3356 → #326 … #328 → #334）。Phase 41〜46 は Phase の単位の登録で、細かい子タスクへの分割は着手前の検討で行う（見通せない段階では粗い単位で登録する。レモンの指示）。
- **調査を始めるときの材料**（どれも未完了・未照合）：
  - 約 100 行の関数（命令を `case` で分ける解釈ループ）をネイティブにコンパイルすると、Zig が「evaluation exceeded 1000 backwards branches」のエラーを出した（`src/native/rt.zig` の inline 関数の呼び出しが多い関数。原因は未調査。Phase 43 の対象）。
  - 同じ作者の Forth 処理系 ForthSigma に、6502・Z80・ARM7 の解釈の測定と、窓・音・入力のホスト層がある。手法を参考にし、実装は独自に行う（写せるコードは写してよい）。

以下は 2026-12-01 の時点の記録。

リポジトリ：Windows は `D:\home\source\zig\zilisp`、Linux マシンにも同じリポジトリがある（github fukuyori/zilisp）。2026-12-01 に Windows で状態を確認した。
作業を引き継いだら、この文書を最新の状態に書き直すこと（古い状態を残さない）。
次のセッションでは、報告の前に必ず `git status -sb`・`git log --oneline -3`・`gh release list`・`git ls-remote --tags origin`・`tque ls` で確かめ直すこと。

## 0. 2026-12-01 のセッションで変えたこと（次に必ず読む）

- **Zig 0.17.1 に移行した**（`f109b42`）。`build.zig.zon`・`scripts/build-release.ps1`・CI・文書。`docs/zig-std-usage` の照合をやり直し、結果は 0.17.0 と同じ（`tests/zig-probe` 13 件成功、bignum の基数 8・32 の不具合の回避はまだ要る、x86_64-linux の Debug で `@call(.always_tail)` はまだコンパイルエラー）。移行時の試験：Windows・Linux とも fmt・test・lang-test 91/91・native-test 49/49 成功、CI の 3 つの OS も native-test まで成功。
- **CI はタグの push のときだけ走る**（`0912482`）。`test.yml` は `workflow_call` だけで、`release.yml`（`v*` タグ）から呼ばれる。main への push・pull request では走らない。README の test のバッジは消した。新しい設定でタグの CI が走ることは未確認（次のリリースで確かめる）。
- **手元の試験のスクリプト**（`34a4e82`・`fd61dcc`）：`scripts/test-prepush.ps1`（Windows と Linux マシンを並行）、`scripts/test-linux.ps1`（Linux だけ）。手順は `docs/linux-test.ja.md`。Linux マシンの接続先は公開しないので、実行のたびにコマンドの中で環境変数 `ZILISP_LINUX_HOST`・`ZILISP_LINUX_REPO` を設定する（Windows の環境変数には登録しない。レモンの決定）。2026-12-01 の実測（全部の段）：Windows 約 14 分（lang-test 96 秒、native-test 765 秒）、Linux 約 40 分（lang-test 241 秒、native-test 2149 秒）。
- **試験の進め方（レモンの指示）**：試験は 1 つのタスクが終わったときに 1 回だけ、タスクの規模に合わせて走らせる。タスクの途中（Codex の各回・レビューの手直し・コミットの前）では走らせない。Codex への途中の依頼は構文と書式の確認（`zig fmt --check`・`git diff --check`）だけにする。Codex が最後の状態で走らせて報告した試験は、Claude は走らせ直さない。push の後に CI を待たない。Linux で試験するのは、OS に依存する変更・Zig の版の更新・リリースの前だけ。
  - 規模の目安：文書だけ → なし／スクリプト・CI の設定 → そのスクリプトを短い段で動かす／VM の範囲の機能 → Windows で fmt・test・lang-test／ランタイム・GC・コンパイラーの中心・ネイティブ → Windows で全部の段／OS 依存・Zig の版 → `test-prepush.ps1`。
- **タスクの登録**：試験はタスクの終わりに行うので、タスクは単独で終えて試験してコミットできる大きさで登録し、備考に終わったときの試験の範囲を書く。0.4 と 0.5 のタスクはこの基準で整理した（§3）。
- **分担**：コードは Codex が書き、Claude がレビューする。Linux での作業は Linux マシンの Codex に頼む（`zsh -lic` で起動。tque の備考を連絡に使える。tque は Dropbox で共有されるので、両方から同時に書き込まない）。
- **未解決の試験の課題**：native-test は試験ファイルごとにランタイム全体をコンパイルし直す（`tools/native_test/main.zig` 157 行。49 回）。1 つの実行ファイルにまとめれば大きく短くなる見込み（※推測。未着手。tque には未登録）。lang-test・native-test にはファイル名で絞る引数がない。

## 1. 今の状態

- リリース：この文書には書かない。`gh release list` と `git ls-remote --tags origin` で確かめること。
- ブランチ：`main`。処理系の実装の最新は `cbecfe1`（P29）。その後は Zig 0.17.1 への移行・試験のスクリプト・CI・文書の変更だけ。すべて `origin/main` に push 済み。現在の状態は `git log --oneline -3` と `git status -sb` で再確認する。
- **P29（#321、子#534・#535）は受け入れ完了**。standardのaround/before/after、初期化・再初期化、標準クラス再定義と子孫のCPL/スロット再計算、選択的キャッシュ失効、遅延rack更新、change-class、前方参照、find-classの登録・解除を追加した。実装は `src/lisp/clos-update.lisp` と `generic.lisp`。範囲・結果は `docs/clos-phase29-plan.ja.md`、レビューは `docs/clos-phase29-claude-review.ja.md`（英語原文も保存）。
  - Claude Codeは初回4件、限定再確認3件。別名とproper name、失敗時のplaceholderの後始末、legacyクラスの実体CPLを修正。SBCLの挙動予測が実測と違ったケースは記録し、実測と原文に基づいて扱った。初回1回・限定再確認1回で区切った。
  - 教材Level21-B完成コードはDEFCOMMANDの名前付きblock欠落を補正して比較した（SBCLも元コードにコンパイルエラーを報告）。Level21-Aの修飾子・初期化も比較した。候補A955件は一致566・both-error362・出力差1・Zilispのみエラー26・SBCLのみエラー0・timeout0。P28からの変化8件はすべて改善。結果は `compatibility/eval-check-sbcl-2.6.10-p29.tsv`。Readerは1079/23/5/0で同じ。
  - 確認済み：単体Debug・ReleaseSafe・ReleaseFast、言語91/91、ネイティブDebug重点2/2（通常・GC stress）、クロス5種、fmt。全49件のネイティブReleaseFastも通常・GC stressとも成功。ネイティブDebug全体・Windows/macOSの実機実行は未実施。
- **P28（#320）は受け入れ完了**。primaryメソッド、多重・EQLディスパッチ、引数優先順位、次メソッド、メソッド管理、総称アクセサ、print-objectを追加。#536（全クラスの一意なstamp）はCLIで完了。範囲・結果は `docs/clos-phase28-plan.ja.md`、レビュー原文と対応は `docs/clos-phase28-claude-review.md`・`docs/clos-phase28-claude-review.ja.md`。
  - Claude Codeは初回5件・限定再確認1件。キーワード・印字・アクセサの事前検査・inlineメソッドの再宣言を修正。深い再帰で中間フレームを多く使う資源上限は #541に分離（40段成功、600段storage-condition。SBCLは600段成功）。スタック安全上限は維持した。
  - 最終検証：単体Debug・ReleaseSafe・ReleaseFast成功、言語83/83、ネイティブReleaseFast全45/45、Debug新規3/3（通常・GC stress）、クロス5種、fmt成功。全45件のネイティブDebug再実行とWindows/macOS実行は未実施。レビュー修正前に停止した試行は算入していない。
  - 教材955件は一致558・both-error 362・出力差1・Zilispのみエラー34。保存済みの比較との差13件はすべて一致への改善（P27も含む累積差、SBCLの版も異なる）。結果は `compatibility/eval-check-sbcl-2.6.10-p28.tsv`。Readerは1079/23/5/0で以前と同じ。eval-checkの生成MarkdownはSBCL 2.6.7と固定表示するが、今回の実行は2.6.10.168。
  - 教材をcanonical commitから復元し `.work/samples` を再生成した。Level 21-Aの基本5ブロックを連続実行する `clos-level21.lisp` がSBCLと一致。修飾子・初期化フック・再定義はP29、with-slotsはP30。P29への基盤となる。
- **P27の受け入れ範囲は完了**。tque CLIで #319を完了にした（2026-11-12）。#317（P25）・#318（P26）・#378（時刻）・#380（conditionの印字）も完了。P27完了時の0.4（#316）の表示進捗は43%だった。現在値はtque CLIで確認する。
- P27の検証（Linux、Zig 0.17.1）：単体試験Debug・ReleaseSafe・ReleaseFast、lang-test 75/75、クロス5種が成功。ネイティブ全体は28本成功・13本コンパイル失敗の後、失敗分とCLOSの14本を固定ソースで再実行してすべて成功し、全41ケースをカバーした（通常・GC stress）。最終配置のCLOS試験はVM・ネイティブで個別確認済み。詳細と再試験の理由は `docs/clos-phase27-plan.ja.md`。教材の `.work/samples` がなく、reader-check・eval-checkは今回は未実施。Windows・macOSはクロスビルドのみ。
  - Claude Codeのレビュー6件を修正した。記録は `docs/clos-phase27-claude-review.ja.md`。修正後は単体Debug、言語77/77、影響するネイティブ4/4（通常・GC stress）、最後のRuntime再初期化修正はP27限定試験とclos-reviewのVM通常・GC stressで確認した。全42ネイティブケースの再実行はしていない。
- 以前のWindows環境での全体検証（`verify_p215.ps1`）が最後に通ったのは `6d2cde7`（2026-11-11）。以下はP27より前の結果。
  - 結果：test 3 モード、lang-test 73/73、native-test 40/40（Debug・ReleaseFast、通常と GC stress）、クロス 5 種、WSL の試験 126 passed・1 skipped・0 failed、reader-check・fmt、eval-check 一致 545・both-error 362・output-diff 1（Level 13 L455 のファイルのエラーの文面。処理系依存）・zilisp-error 47、起動時間の中央値 13.91 ms（ReleaseFast。最小 13.09 ms）。
  - 所要時間は 1,119 秒（約 19 分。ほかのビルドや試験と並行しないとき）。
  - reader-check の数（`zig build reader-check -- .work/samples`）：both-ok 1079、both-error 23、zilisp-only-error 5、sbcl-only-error 0。
- **未確認**：macOS での時刻の関数の動作（クロスビルドが通ることだけ）、夏時間のある地域の動作、WSL の 1 skipped が前から同じ試験か（2026-11-06 から）。起動時間の中央値が `996b98d` の 13.44 ms から 13.91 ms になったのが、測定のばらつきか変更の影響か。

## 2. P26（defstruct）と時刻の関数のまとめ

### 決めたこと

- 2026-11-10 のレモンの決定（「推奨で進めて」）：構造体は専用のオブジェクト（`ObjKind.structure`。スロットを直接並べる）／範囲は設計書 §10.5 の項目と周辺の標準機能（`#S`・`copy-structure`・`equalp`・`typep`）で、`(:type list)`・`(:type vector)`・`:named`・`:initial-offset` は `zilisp:unimplemented`／スロットの `:type` は構築子と `setf` で検査する／#378（時刻）を P26 の前に入れる。
- 2026-11-11 のレモンの決定（案 A。Codex 8 回目）：reader が型を確かめるのは、reader が `#S` で作った構造体だけ。reader macro が作った・書き換えた構造体の型は reader macro の責任。
- 2026-11-11 のレモンの決定（Codex 10 回目・15 回目）：次は直さず、処理系依存の一覧に書く。
  - reader macro が、reader の作った構造体に後から `#n#` を `setf` する形（案 A の範囲）。
  - ラベルの中の大きな `#S`（4,096 個より多くのオブジェクト）の型のエラーの通知が、ラベルの終わりまで遅れること。
  - コンマをふつうのリストで表すので、内部のシンボルを直接書いたリスト（`` `(a . (zl-sys::unquote-splicing b)) ``）がコンマと同じに扱われること（`comma-as-list`。SBCL と同じにする作業は tque #533）。
- Codex のレビューは 15 回目で区切った（2026-11-11、レモンと確認）。15 回目の後は処理系のコードを変えていないので、16 回目は依頼していない。11 回目からの指摘は reader の一般の動作（`#S` の後の文字、リストの閉じ括弧、ドット、コンマ）で、Phase 26 の本体（構築子・アクセサ・印字・型・時刻）には 10 回目から指摘が出ていない。

### 内容と場所

- 内容：設計書（英日）の §10.5 と「Phase 26 の実装」の節（Codex の各回の指摘と修正もここにある）、CHANGELOG（英日）の Unreleased。
- 実装の場所：`src/primitives/structures.zig`・`src/primitives/time.zig`（新規）、`src/lisp/boot.lisp` の末尾（時刻、defstruct の順）、`object.zig`・`gc.zig`・`types.zig`（`recordTypep`・`slotCheckable`）・`equalp.zig`・`hashtables.zig`・`streams.zig`（`hasLispPrinted`・`inLispPrinter`）・`pprint.zig`・`printer.zig`・`reader.zig`・`value_builder.zig`（`structure`・`labelFinish`・`isSplicing`）・`functions.zig`（`fboundp` の `(setf 名前)`）。
- 受入（Level 19）：`defstruct` で止まっていた 10 ブロックはすべて SBCL 2.6.7 と同じ出力。教材の `defstruct` の 31 ブロックと `get-universal-time` の 1 ブロックが一致になった。
- 試験：言語試験は `defstruct.lisp`（基本）・`defstruct-read.lisp`（`#S` の読み取り、`#n#`、Codex 10〜14 回目で足した reader の例）・`defstruct-review.lisp`（レビューで足した例）・`time.lisp`。SBCL と違えた動作（別名、`comma-as-list` など）は、期待値が SBCL の出力である言語試験には置かず、`src/compiler/eval_test.zig` の最後の test に置いた。
- README（英日）：タグ `v0.3.0` より後のコミットで作った condition・構造体・時刻の 3 行を、「0.3.0 の後に実装したもの（0.4 に入る予定）」の見出しの下に置いた（2026-11-11、レモンの指示。CHANGELOG の「Unreleased」と同じ分け方）。
- コミット：P26 と時刻は `7cb07fe`。Codex の修正は 1 回目から順に `14c8a75`・`6c6110e`・`8473f4d`・`54ac755`（`defstruct.lisp` を 3 つに分ける変更も）・`f29570a`・`d7f1866`・`6f1ab7e`・`14a9210`（案 A）・`cdf4946`・`7610a8b`・`b46ea09`・`28af74f`・`5ef5884`・`b13505d`、15 回目の対応（文書と単体試験だけ）は `6d2cde7`。試験の実行器の並列化は `ffea1fb`（native-test）と `996b98d`（lang-test・eval-check）。
- Codex の依頼と結果：`C:\Users\n_fuk\AppData\Local\Temp\claude\2b38cd32e55d8954\d4a5fc96-8737-44b4-9d02-2040df687ef5\scratchpad\codex\` の `request1.md`〜`request15.md`・`result1.md`〜`result15.md`。再現のスクリプトは、その 1 つ上のフォルダの `r1.lisp`〜`r25.lisp`。

### 実装の要点（次に触るときに要ること）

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

### 意図した SBCL との違い

`tests/differential/impl-dependent.toml` にある（2026-11-11 の時点で、全体は 50 項目、`since = "Phase 26"` は 11 項目。CLHS の節は原文で確かめていない）。Phase 26 で足した主なもの：

- 初期値のない `&aux` のスロットは NIL。type-error の expected-type は書いた型のまま。構造体のリテラルはコンパイルできない。`:include` の裸のシンボルの書き換えは受け付ける。
- その土地の時刻の求め方（Windows 以外は `/etc/localtime`。環境変数 `TZ` は見ない）。
- 入れ子のラベルで互いを指す型のある `#S` は、解決した後の値が型に合えば読める。reader macro が別の場所に保存した構造体の中の `#n#` も置き換えて型を確かめる。reader macro が複製して元だけを書き換えた構造体の型は確かめない（`sharp-s-copied-by-reader-macro`）。
- 未解決のラベルの中の別名は解決した値になる（`sharp-equal-alias-of-pending-label`）。大きな `#S` の型のエラーの通知の遅れ（`sharp-s-large-in-pending-label`）。コンマの表し方（`comma-as-list`）。
- エラーの handler の中の recursive な `read` が外側のラベルを参照できない（`recursive-read-in-handler`。Phase 25 からの制限で、`#.` の中のエラーでも同じ。handler には読み取りの途中の状態を引き継がない：`thread.zig` の `callSignalHook`。2026-12-01 に tque #1583 として 0.5 に登録した）。
- reader macro が持ち出した仮の値そのものを、利用者のコードが構造体以外の場所に入れた場合は、置き換わらずに残る（読んだ結果の外はたどれない。SBCL も内部の印が残る）。

## 3. 次の作業（tque）

### 次のセッションで最初に行うこと

1. Git・リリース・tqueをCLIで再確認する（`tque ls --root 316 --tree`）。完了タスクは既定の一覧で非表示になるため、`--all` を付ける。タスクの保存ファイルを直接読まない。
2. **0.4 の残りを片付けてリリースする**（2026-12-01 に提案した順。2026-12-26 にレモンの「すすめて」を受けて開始）：
   1. #377 印字の再帰で落ちる：#1594 計測（2026-12-26 完了。結果は下の「関連する残作業」の #377）→ #1595 残りのスタックの検査 → #1596 推測の 2 件の確認。重大度が高く、ランタイムに触れるので先に行う。
   2. #1581・#1597 印字の違い 2 件（小さい。377 と同じ印字の部分）。
   3. #379：#1578 type-of（2026-12-26 完了）→ #1580 deftype（同日完了）→ #1579 subtypep（同日完了）。
   4. #344 Level 17 を SBCL と比べる（2026-12-26 完了）。本文のソース 5 ファイルと `run.lisp` のコマンドの処理、使用例、練習課題 5 つ、対話メニューを SBCL・VM・ネイティブで実行した。書き出したファイルは 3 者で一致。表示の違いは、ハッシュ表のアドレス、ファイルがないときのエラーの文面、`top-words` の件数の 3 つ。`top-words` は教材が `(sort pairs …)` の後の `pairs` の長さを使っているためで（`sort` は破壊的）、SBCL では日本語の例の 6 語のうち 4 語しか出ない。Zilisp で直す点はない。ASDF・Quicklisp・cl-ppcre・bordeaux-threads・`save-lisp-and-die` を使う例は対象外。
   5. #1582 0.4 リリースの作業：版を 0.4.0 に上げ（`e340aec`）、2026-12-26 に同じコミットで全部の段の試験に成功した。**残りはタグ `v0.4.0` とリリースで、レモンの指示を待つ。** 別の日にリリースするなら、CHANGELOG（英日）の 0.4.0 の日付を直す。
      - Windows：test 145/145、lang-test 94/94、native-test 52/52（1,102 秒）
      - Linux：test 144 件成功・1 件スキップ、lang-test 94/94、native-test 52/52（2,306 秒）
      - macOS（arm64）：test 144 件成功・1 件スキップ、lang-test 94/94、native-test 52/52（2,761 秒）
3. 0.4 の後は 0.5（#322）：#323（P30）の範囲と受け入れを具体化する。子#341のmacrolet・symbol-macrolet・define-symbol-macro・環境オブジェクト・compiler-macroを調べ、with-slots/with-accessorsとREPL診断の統合順を決める。`compatibility/eval-check-sbcl-2.6.10-p29.tsv` の残るZilispのみエラー26件をLevel 1–21とそれ以降に分け、P30の対象だけを受け入れ一覧にする。

### P29を変更する際の実装上の注意

- 標準クラス記述は16要素。9=self、10=直接のdefault-initargs、11=上位クラス実体、12=CPL実体、13=利用キャッシュ、14=予約、15=生成アクセサメソッド。名前でクラス同一性を判定しない。
- 再定義では候補となる子孫の記述を検証してから公開し、旧stampのキャッシュだけを失効する。rackを先に交換してから更新フックを呼ぶ。共有→localの値と未束縛状態も保持する。
- standard defclassを別名で実行した場合は新規クラス。同種のcondition/structureの別名定義は、SBCL実測に合わせて実体を更新しproper nameを保持する。ここを同じ処理にまとめない。
- conditionのreaderはクラス実体を捕捉し、reportとlegacy CPLも実体で参照する。元名の解除後に名前で再解決すると不具合が再発する。
- クラスレジストリは強参照。独自メタクラス・独自メソッド結合・弱参照回収は未実装。深い総称関数再帰の改善は#541。
- 主な回帰試験：`clos-lifecycle.lisp`、`clos-lifecycle-review.lisp`、`clos-methods-level21.lisp`、`clos-castle.lisp`と同名のGC stress版。内部の選択的失効・rollback・SBCLとの差は `src/compiler/eval_test.zig` のP29試験。
- 教材と実行ログの一時ファイルは `/tmp/zilisp-p28-curriculum`・`/tmp/zilisp-p29-review`。消える可能性があるため、根拠はリポジトリ内の計画・レビュー文書・比較TSVを優先する。


- P28（#320）とstampの#536は完了。P29（#321・#534・#535）もtque CLIで完了にした。P27（#319）も完了。次は 0.4 の残り（上の「次のセッションで最初に行うこと」）、その後に #323（P30）。
  - P27ではrack方式を採用した。比較計測・受け入れ範囲・実装・検証結果は `docs/clos-phase27-plan.ja.md`（英語版 `docs/clos-phase27-plan.md`）。実装は `src/primitives/clos.zig` と `src/lisp/clos.lisp`。
  - #536（P28の子）は完了：組み込み・condition・構造体も一意な正のstampを持つ。古いrackの更新もP29で実装した。#541は中間フレーム削減の独立した改善。
  - #534・#535（P29の子）は上記に含む。P30では#341（macrolet・symbol-macrolet等）とwith-slots/with-accessorsの統合も扱う。
- 0.4（#316）は 2026-12-01 に整理した。残りは #344（Level 17 を SBCL と比べる）、#377（印字の再帰で落ちる。子 #1594 計測 → #1595 th.call の検査 → #1596 推測の 2 件の確認）、#379（子 #1578 type-of・#1579 subtypep・#1580 deftype）、#1581・#1597（下の「見つけた違い」の 2 件）、#1582（0.4 リリースの作業。前のすべてに依存）。各タスクの備考に、終わったときの試験の範囲を書いた。
- 0.4 から移したもの：#349 印字の速さ → P39（#335）、#350 exit・quit → P30（#323）、#351 デバッガ（段階 1 の #356 を含む）・#541 CLOS の深い再帰 → 0.5（#322）。0.5 には #1583（handler の中の recursive な read）と #1584（backquote のコンマ。下の #533 を登録し直したもの）も登録した。
- 0.5 に移した項目の詳細：
  - #350 exit・quit（`*exit-hooks*` を入れるかは未決定）。
  - #351 デバッガ：要件は `docs/debugger-requirements.ja.md`（英語版 `debugger-requirements.md`。v1.1、`b615282`）。外部のツール（GUI を含む）とエージェントとの連携を同じ重みで優先し、REPL のデバッガは後。0.5 に入れるのは段階 1（#356。子 #1585〜#1593 に分けた：中核の基本、`break`・`*break-on-signals*`、JSON の出力、MCP の最小）。調査の記録は `C:\Users\n_fuk\AppData\Local\Temp\claude\2b38cd32e55d8954\9f49964b-3593-43ef-814e-feeb4feff29d\scratchpad\dbg\survey\`。
    - 次にするのは要件の文書の v1.2（英日）。段階 1 に `assert` の場所の問い合わせを加える：`y-or-n-p`・`yes-or-no-p`（いまは未定義）を足し、`continue` の restart の `:interactive` で場所ごとに SBCL と同じ「The old value of X is 1.」「Do you want to supply a new value?  (y or n)」を出す（CLHS は `continue` の前に場所を変える機会を求める）。`*break-on-signals*`（Codex P25 1 回目 #7）も段階 1。
- 関連する残作業：
  - #377 印字の中の再帰でスタックが溢れるとプロセスが落ちる（重大度は高）。report の中で自分の condition を `~A` で印字する・`~/名前/` の中で同じ `~/名前/` を使う・`pprint-logical-block` の再帰・pprint-dispatch の関数の中で同じ型を印字すると、終了コード -1073741819 と `Stack overflow (no address available)` で落ちる（ふつうの関数の再帰は storage-condition になる）。`*print-circle*` なしで循環リストを印字しても落ちる（2026-11-11 に `(print (read-from-string "#1=(#2=#1# #2#)"))` で起きた）。構造体の `:print-function` の中で自分を印字する場合と、自分を指す構造体の `equalp` も同じ種類と推測される（※推測です。試していない）。Zig の関数を挟んだ入れ子の上限（`max_native_depth = 1000`。`src/runtime/thread.zig`）に届く前に Zig のスタックが溢れると推測される（※推測です。zilisp.exe のスタックの大きさは未確認）。直し方の案：生成した実行ファイルと同じ残りのスタックの検査（`src/native/rt.zig` の `stack_limit`）を `th.call` にも入れる。直す前にスタックの大きさと 1 段の使用量を測る。
    - **計測の結果（#1594、2026-12-26。上の推測の 3 点はこれで確かめた。全部の数値は tque #1594 の備考）**：zilisp.exe のスタックは 16 MiB。1 段の使用量は、report で `~A` が Debug 56,680・ReleaseSafe 6,722・ReleaseFast 5,825 バイト。Lisp の関数を挟む種類（report・`:print-function`・`~/名前/`・`pprint-logical-block`・pprint-dispatch）は、Debug だけ落ち、Release では段数の上限が先に効いて storage-condition になる。**循環リストの印字と、自分を指す構造体の `equalp` は、ReleaseFast を含む 3 つの最適化すべてで落ちる**。この 2 つは `th.call`・`vm.run` を通らないので、#1595 では印字と `equalp` の再帰にも検査が要る。
    - **実装（#1595・#1596、2026-12-26。Windows と Linux で試験に成功。macOS は下の修正の後に成功）**：Codex が実装し、Claude がレビューした（2 回）。残りのスタックの検査を `Thread.call`・`vm.run`・印字・`equalp` の再帰に入れ、`zilisp` のスタックを 64 MiB にした。境界の求め方は `src/runtime/stack.zig`、設計は詳細設計書 §6.7。1 回目は境界を `threadlocal` で毎回読んでいて native の fib が約 7% 遅くなったので、`Thread.stack_limit` に移した。残った差は、Zig から Lisp の関数を何度も呼ぶ native の sort で約 1.6%。
    - 試験（2026-12-26、Windows）：fmt・test・lang-test 103/103・native-test 61/61（Debug、通常と GC stress）成功。native-test は test・lang-test と並行で 2,366 秒。Linux（`39545dd`）：fmt・test（143 件成功、1 件スキップ）・lang-test 103/103・native-test 61/61（4,870 秒。うち `stack-pretty` の GC stress の 1 件が 45 分以上）成功。`--gc-stress` は起動処理だけで ReleaseFast でも約 18 秒かかる（変更の前も同じ）ので、試験のファイルを 1 つ増やすたびに時間が延びる。このため、溢れの言語試験は `stack-equal` だけを残し、ほかの 13 件は `src/compiler/eval_test.zig` の単体試験に移した（移した後、Windows で test・lang-test 92/92 成功。native-test は未実行）。
    - **macOS の実機（arm64、macOS 27.2.1、2026-12-26）**：`32418d4` で fmt・test・lang-test は成功、native-test は 46/50（`cases`・`exit-cases`・`functions`・`local-functions` が storage-condition）。`stack.zig` が `RLIMIT_STACK`（約 8 MiB）で切り詰めていたため。`pthread_get_stacksize_np` だけを使うように直し、`35b00ff` にこの修正を当てて test（141 件成功、1 件スキップ）・lang-test・native-test の 7 件（失敗した 4 件と `stack-equal`・`deftype`・`clos`）が成功。
    - **`equal` と reader（#3904、2026-12-26。Windows・Linux・macOS で確認）**：car で自分を指すリストどうしの `equal`（`equal` のハッシュ表・`:test` が `equal` の列の関数を含む）と、極端に深い入れ子の読み取りも storage-condition にした。速度は変更の前とほぼ同じ。試験（Windows）：fmt・test・lang-test 105/105・native-test 63/63（2,215 秒）成功。コンパイラー・`format`・`fillContents` などの再帰には、まだ検査がない（試していない。tque には未登録）。
  - #379（2026-12-26 完了）。`subtypep`（#1579）：`src/primitives/subtypes.zig`。SBCL と 121 種類の型の全組（14,641 組）と、無作為に作った 6,000 組を比べた。確定した答えの違いは 13 組だけで、どれも表現の差（複素数・base-string がないことなど。`impl-dependent.toml`）。Windows で fmt・test 145/145・lang-test 94/94 成功。`deftype`（#1580）は 2026-12-26 に実装した（展開は `types.typeExpand`。`defclass` のスロットの `:type` は SBCL の既定と同じく検査しない。Windows で fmt・test 142/142・lang-test 93/93 成功、native-test は `deftype.lisp` だけ）。`type-of`（#1578）は 2026-12-26 に実装した（`src/lisp/clos-update.lisp`。`(setf class-name)` も追加）。Windows で fmt・test・lang-test 92/92 成功。native-test は未実行。`print-unreadable-object` の `:type t` は `type-of` を使っていないので、整数などでは SBCL と違う（`1` は SBCL が `#<BIT >`、Zilisp が `#<FIXNUM >`）。
  - #533 backquote のコンマを専用のオブジェクトで表す（Codex P26 15 回目。backquote の展開・印字・ネイティブの定数の読み込みに及ぶ見込みで、範囲は未調査。設計の検討から始める）。
- **見つけた違い（2026-12-01 に tque #1581・#1597 として登録した）**：
  - #1581・#1597（2026-12-26 に修正）：`~T` は pretty stream でも `*print-pretty*` が NIL なら何も書かない（`format.zig` の `dirT`）。`#<…>` は `boot.lisp` の `zl-sys::%print-unreadable-object` にまとめ、pretty printing のときは論理ブロックとして書く。SBCL と 377 行＋19 行を比べて一致。
  - 残った違い（2026-12-26 に Codex が調べた。tque には未登録）：関数・パッケージ・ハッシュ表・ストリーム・クラスの `#<…>` は、pretty printing で `*print-level*` の限界の深さにあるとき SBCL は `#`、Zilisp は全部書く。ストリームとクラスは表記も違う。
  - エラーの handler の中の recursive な `read` が外側のラベルを参照できない（§2 の `recursive-read-in-handler`）。
  - `(:type list)`・`(:type vector)`・`:named`・`:initial-offset` の `defstruct`、`get-internal-real-time`・`get-internal-run-time`・`internal-time-units-per-second`・`sleep`（どれも未実装）。

## 4. リリースの手順（0.3 で決めたこと）

- `docs/version-update-checklist.md` のとおり：バージョンの更新 → 試験 → コミット → タグ `v<版>` の push → GitHub Actions がビルドしてリリースを登録。
- 署名付きの Windows の配布物は、レモンが `scripts/build-installer.ps1 -Sign` で作り（出力は `dist\release\`）、`gh release upload v<版> <ファイル> --clobber` で差し替える。Claude は配布物を作らない。
- リリースに `SHA256SUMS.txt` は付けない。リリースノートと README に、署名の有無を書かない（2026-11-04 の決定）。

## 5. 作業の進め方・道具

- 開発の進め方（P25・P26 の反復レビューを受けた改善）：
  1. Phase の開始時に、実装する範囲・受け入れ条件・重要な相互作用（循環参照、エラー経路、既存機能との組み合わせなど）・対象外を短く決める。新しい表し方や設計上の選択肢がある場合は、案と推奨を示して決定を受ける。
  2. 実装と受け入れ試験をそろえてから、Phase の範囲と差分を指定した読み取り専用レビューを依頼する。レビュー依頼では、見つかった指摘を重大度・再現例・根拠とともに一括で報告するよう求め、対象外の既存動作を調べる場合は別項目に分けてもらう。
  3. 指摘は Zilisp と利用可能なSBCL（この環境は2.6.10.168）で再現を確かめ、既存2.6.7の期待値は版の違いだけで上書きせず、関連する修正と試験をまとめて行う。誤った入力を拒む修正では、拒むべき入力だけでなく「拒んではいけない形」も SBCL で確かめて試験に入れる（P26 の 13〜15 回目で、追加した検査が正しい入力まで拒む問題が続いた）。
  4. 再レビューは通常1回とし、修正箇所とその回帰に絞る。未解決の受け入れ条件、重大な正しさの問題、または試験失敗がある場合は、解消するまで追加レビューを行う。対象外の指摘や合意済みの制限は別タスクまたは処理系依存の項目に記録し、それだけを理由に現在の Phase を広げない。
  5. ソースを変更していないコミットにはレビューを依頼しない。試験は §0 の「試験の進め方」に従い、タスクが終わったときに規模に合わせて 1 回だけ行う（2026-12-01 から。それまでの「修正をまとめるたびに全体」は改めた）。Phase の受け入れ時とリリースの前に、ReleaseSafe・ReleaseFast・クロス・Linux を含む全体検証を行う。各 Phase のレビュー回数と、着手から受け入れまでの日数も記録し、見積もりを更新する。重いネイティブ全体試験はレビュー修正をまとめてから固定ソースで実施し、試験中にソースを変えない。範囲を絞って実施した場合はモード・対象・未実施範囲を明記する。
  - `native-test` は実行中もケースごとにランタイムをコンパイルする。検証対象のソースは終了まで固定し、並行して修正する場合は別のworktreeを使う。P27では実行中に編集したため13本がコンパイル段階で失敗し、失敗分の再実行が必要になった。
- 新しい Phase の始め方（P26）：教材の使い方・設計書・既存のコードを調べ、決めること（表し方・範囲など）を案と推奨つきで短く示してから、受け入れ条件と対象外を決めて実装する。
- 全体の検証のスクリプト：`C:\Users\n_fuk\AppData\Local\Temp\claude\D--home-source-zig-zilisp\e5761a66-3281-40a8-9ff1-762483b07fc1\scratchpad\verify_p215.ps1`（PowerShell でバックグラウンドで実行。約 19 分（native-test を並列にする前は約 70 分、lang-test・eval-check を並列にする前は 22〜28 分）。出力は最後にまとめて出る。要約は `Select-String '^== |passed|failed|eval-check:|startup|error:'`）。走っている間は作業ツリーのソースと試験を変えない（`zig-out` も作り直される）。変えるときは git worktree（例 `D:/tmp/zl_fixNN`）で作業し、検証が終わってから写す。
  - worktree で PowerShell の `Set-Location` を使っても、`[IO.File]::WriteAllText` などの .NET の関数の相対パスは元のディレクトリを指す（2026-11-06 に、メインのリポジトリのファイルに書いてしまい、すぐ戻した）。.NET の関数には絶対パスを渡す。
  - lang-test と eval-check も並列に実行する（2026-11-11 から。`tools/lang_test/main.zig`・`tools/eval_check/main.zig`。環境変数 `ZILISP_LANG_TEST_JOBS`（既定は論理プロセッサの数で 1〜16）・`ZILISP_EVAL_CHECK_JOBS`（既定は半分で 1〜8））。lang-test は、同じ名前の試験（eval と gc-stress は同じ `.zig-cache/lang-tmp/<名前>/` にファイルを書く）を 1 つの組にして順に実行し、組どうしを並列にする。lang-test は約 280 秒から 49 秒（順次なら 244 秒）、eval-check は約 160 秒から 28 秒。eval-check の結果（545・362・1・47）と `compatibility/` のファイルは変わらない。
  - 言語試験の時間のほとんどは gc-stress（確保のたびに GC。Debug で通常の実行は全部で 6 秒、gc-stress は長いもので 1 ファイル 40 秒）。生きているデータが多い例を足すと、後ろの例がすべて遅くなる（`defstruct-read.lisp` の 200×200 の例で 156 秒になっていた。30×30 にして 40 秒）。
  - 試験を 1 つずつ手で実行するときは、リポジトリの直下から実行する（試験のディレクトリを作業ディレクトリにすると、試験が `.zig-cache/lang-tmp/` をそこに作り、実行器がその中の `.lisp` を試験として拾って失敗する。2026-11-11 に起こして消した）。
  - native-test は試験を並列に実行する（2026-11-11 から。`tools/native_test/main.zig`。並列の数は環境変数 `ZILISP_NATIVE_TEST_JOBS`、既定は論理プロセッサの数の半分で 1〜8。結果はすべて終わってから名前の順に出る）。38 ファイルの Debug は、順に実行すると約 37 分、8 並列で約 7 分（この機械は 8 コア 16 スレッド）。
- Codex レビュー：`Get-Content <依頼.md> -Raw | codex exec -C 'D:\home\source\zig\zilisp' --skip-git-repo-check -s read-only --ephemeral --color never -o <結果.md> - *> <ログ>`。Codex には `zig-out` ではなく、コピーした実行ファイル（`...\scratchpad\codex\bin\zilisp.exe`）を使わせる（検証が `zig-out` を作り直すため。コミットの前のソースなら `zig build -p <scratchpad の別の場所>` で作ってコピーする）。依頼には「書けなければ `zilisp.exe --eval` で試す」と、直さないと決めたものの一覧を書く。Codex の指摘は、必ず Zilisp と SBCL で再現を確かめてから報告する。P25 の依頼と結果は `C:\Users\n_fuk\AppData\Local\Temp\claude\2b38cd32e55d8954\9f49964b-3593-43ef-814e-feeb4feff29d\scratchpad\codex\`。
- 期待値の作り方：`sbcl --script <ファイル> 2>$null` の標準出力だけを、改行を LF にして BOM なしの UTF-8 で書く。`tests/language/eval/` の `.lisp` と `.expected` は `tests/language/gc-stress/` にも写す（`.args` も置く）。比べるときは、SBCL・Zilisp・`--gc-stress` の 3 つを比べる。
- このLinux環境のSBCLソースは `/home/fuk/source/lisp/sbcl`（読むだけ）。ソースと実行ファイルの版、および既存の2.6.7基準との比較結果は§6に記録した。以前のWindows環境では `D:\home\source\lisp\sbcl` を参照していた。
- 文書の追記：設計書・CHANGELOG・この文書への追記は、scratchpad に Python のスクリプトを Write のツールで書いて実行した（置き換える文字列が 1 回だけ現れることを `assert` で確かめ、改行コードを元のファイルに合わせる。例：`...\scratchpad\doc14.py`）。言語試験への追記は `append.py 追加分のファイル 目印`。
- tque：題名は 200 文字まで（超えると `InvalidInput`）。`tque add <題名> [--parent ID] [--dep ID]`、`tque done <ID>`、`tque ls --root 316`。
- コミットのメッセージは scratchpad のファイル（BOM なしの UTF-8、改行は LF）に書いて `git commit -F <ファイル>` で渡す（PowerShell の here-string を `-F -` に流すと失敗した）。
- agy（Antigravity CLI）：
  - auto モードはこのアカウントでは使えない。`-p` の一度だけの実行は、許可していないコマンドを自動で拒否し、そこで止まる。
  - 使えた設定：`--sandbox --settings <settings.json>`。`permissions.allow` に `command(regex:^…zilisp\.exe … --script D:/tmp/agy_review/<名前>.lisp$)` のような正規表現、`read_file(…)`・`write_file(D:/tmp/agy_review)`、`trustedWorkspaces`。`command(git log)` のような先頭一致は効かない（`command(git)` は git のすべてを許すので使わない）。
  - 設定と依頼の文：`C:\Users\n_fuk\AppData\Local\Temp\claude\2b38cd32e55d8954\e5761a66-3281-40a8-9ff1-762483b07fc1\scratchpad\agy\`。作業用の写しは `D:\tmp\agy_wt`（git worktree。2026-11-11 にも `git worktree list` にある。不要なら `git worktree remove D:/tmp/agy_wt`）。
  - 2026-11-04 15:32 の時点で利用の上限に達していた（今使えるかは未確認）。
  - `C:\Users\n_fuk\.gemini` は事前の許可の範囲外。
- タグの作成と push：`.claude/settings.local.json`（レモンが作成。git には入らない）で `Bash(git tag -a v*)` と `Bash(git push origin v*)` を許可した。auto モードの判定は、自分で設定ファイルを作ることを `[Self-Modification]` として拒否する。
- native-test の実行器を、別のディレクトリに使う方法（再現の試験に便利）：
  PowerShell で `Get-ChildItem .zig-cache\o -Recurse -Filter zilisp-native-test.exe` の新しいものを探し、`<実行器> zig-out\bin\zilisp.exe (Get-Command zig).Source <ディレクトリ> src\lib.zig <キャッシュ> Debug`（ディレクトリに `名前.lisp` と SBCL の出力の `名前.expected` を置く）。
- 言語試験の実行器は標準入力を渡せない。標準入力の試験は `eval_test.zig` で `streams.shareStdinReader` と `std.Io.Reader.fixed` を使う。`eval_test.zig` の `evalText` はスレッドなしで読むので、`#S` と `#.` は `read-from-string` を通して試す。
- 教材の1章のブロックを SBCL と比べる簡易のスクリプト：`C:\Users\n_fuk\AppData\Local\Temp\claude\2b38cd32e55d8954\9f49964b-3593-43ef-814e-feeb4feff29d\scratchpad\cmp.sh 開始番号 終了番号`（番号は `.work/samples/index.tsv`。Level 13 は 453〜485）。
- シェルの注意：
  - Bash の heredoc は、`<<'EOF'` と引用していても、本文に引用符やバックスラッシュが多いと壊れる（「unexpected EOF」で失敗する、`\\` が `\` になる。2026-11-10 に Lisp・Zig・設計書の文で起きた）。そういう文は Write・Edit のツールで書く。
  - Bash の `sed` で `\t`・`\a`・`\\` を含む文字列を書くと壊れることがある。`grep -c $'\r'` は Git Bash では行数を返すことがあり、改行コードの確認に使えない（Python で数える）。Bash の `sed` で `/…/` の範囲を書くと、Git Bash がパスに変えてしまう。`git diff --name-only` は日本語のファイル名を引用符と 8 進数で出すので、ファイル名を使うときは `git -c core.quotepath=false`。
  - Bash で `cd` した後は、作業ディレクトリが変わったままになることがある。絶対パスを使う。

## 6. 気づいたこと・未確認のこと

- SBCL の版による動作差（2026-11-12 に確認）：この環境の `/usr/local/bin/sbcl` は `SBCL 2.6.10.168-29d0bbc7f`。ソースは `/home/fuk/source/lisp/sbcl`（`sbcl-2.6.10-168-g29d0bbc7f`、commit `29d0bbc7fc949ba7ede32740d45bf9881049692f`）。`tests/language/eval/*.lisp` 40 本を一時コピー上で `sbcl --script` により実行し、2.6.7 から作った `.expected` と照合したところ、38 本は一致し、`unicode.lisp` と `conditions.lisp` に差があった。期待値と互換性記録は変更していない。
  - `unicode.lisp`：Unicode 15.0.0 基準の期待値に対し、2.6.10 では `ǅ` の行が `(453 NIL T T T)`・`(NIL NIL NIL 453)` から `(452 T T T T)`・`(T T T 454)` に変わり、印字も `ǅ` から `|ǅ|` になった。SBCL 2.6.10 のソースには Unicode 18.0.0 への更新がある。現在の差は `tests/differential/impl-dependent.toml` の `char-case-titlecase`・`reader-symbol-normalization` と関係する。
  - `conditions.lisp`：2.6.10 では定数の `x = 3` を `check-type` で検査する例で、コンパイラが挿入した型検査の `SIMPLE-TYPE-ERROR` が出る。106行目のhandler-caseの例は `Value of X in X is 3, not a STRING.` を出力し、109行目からのstore-valueによる回復例では終了コード1で途中終了する。一方、`x` を `(read-from-string "3")` から取得する動的な例は、同じ2.6.10でも従来の `The value of X is 3, which is not of type STRING.` を出す。一般のcheck-typeの文面が一律に変わったという意味ではない。ソース履歴には `c48b71254`（`check-type` 展開の変更）がある。
  - 以上は2.6.7基準の試験40本での照合であり、SBCL 全体の網羅比較ではない。既存の基準値は維持し、2.6.10 の結果は追加の比較対象として扱う。
- リポジトリの直下に、空のディレクトリ `pathnames/pathnames/` と `x/sub/x/sub/` がある（2026-11-06 に存在を確認。2026-11-11 にも `pathnames`・`x` があることを確認。git は空のディレクトリを追跡しないので `git status` には出ない）。Phase 23 のパス名の試験で作られたもの（※推測です）。消すかどうかはレモンが判断する。
- `#.` の中で標準入力を読み足す件の単体テストは、修正前のコードで失敗することを確かめていない。
- 処理系依存の一覧（`tests/differential/impl-dependent.toml`）に、Phase 24 で 3 項目、Phase 25 で 5 項目、Phase 26 で 12 項目を足し（うち 1 項目は Phase 25 からの制限）、Phase 25 の「リストの中の condition の印字」を外した。2026-11-11 の時点で全体は 50 項目。
- WSL の単体テストの 1 skipped が前から同じ試験かは未確認（2026-11-06 から）。
- CI の警告：Node.js 20 の非推奨（`actions/checkout@v4`・`actions/download-artifact@v4`）と、`ubuntu-latest` の Ubuntu 26 への移行（2026-11 時点。今の状態は未確認）。
