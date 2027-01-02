# Zilisp FFI・外部メモリ・OS の機能・ロードの設計（Phase 31）

[English](ffi.md)

| 項目 | 内容 |
|---|---|
| 版 | 1.1（2026-12-31。1.0 への Codex のレビューの 12 件を反映） |
| tque | #324 |
| 上位の文書 | 基本設計書 v0.4 §5.4・§10.2・§11、詳細設計書 §3.6・§3.8・§6.1 |
| 受け入れの条件 | 同じ Lisp のプログラムが Windows x86-64・Linux x86-64・macOS AArch64 で動く。外部メモリの解放後の使用・二重の解放・範囲外の読み書きが condition になる（保証の範囲は §4.2） |

§3.1・§3.2 は段 2 の実装を反映した。§3.3 以降は後続の段の設計。

## 1. 決定（2026-12-31、レモンが承認）

| 番号 | 決定 | 理由 |
|---|---|---|
| F1 | Linux の配布物を、musl の静的リンクから glibc の動的リンク（2.28 以降）に変える。musl の静的リンクもソースからビルドでき、そこでは FFI を使うと `zilisp:unimplemented` を通知する | 静的リンクでは OS の共有ライブラリを使えない（§2）。Phase 45 の窓と音にも必要 |
| F2 | C の関数の呼び出しは自前で実装する。libffi は使わない | 外部依存を増やさない。型は整数・ポインタ・浮動小数に限る |
| F3 | ロードは `require`・`provide` などの標準の機能と、最小の `asdf` に限る。本物の ASDF は動かさない。`ql:quickload` は Phase 32 以降 | 作業の範囲を見通せる |

F1 により、glibc 2.28 より古い Linux と、glibc のない Linux（Alpine など）では、配布物が動かない。

## 2. F1 の根拠（2026-12-31 に WSL の Ubuntu、glibc 2.43 で計測）

- 共有ライブラリの読み込み：静的リンクの版は、`libm.so.6` を名前で見つけられず、絶対パスで開いても `pow` を取り出せない。動的リンクの版は `pow(2, 10)` が 1024 を返し、`libX11.so.6` も開ける。
- Zilisp の本体を両方で作って比べた。入れ子のリストの印字が限界になる深さの範囲（5 万は成功、10 万は `storage-condition`）は同じだった。動的リンクの版が求める glibc の版は 2.28。
- 速度は、実装の後に Linux の実機で測り直した（2027-01-02、ReleaseFast、glibc 2.43）。動的リンクの版は、9 本のプログラムのうち 8 本で 2〜13% 遅い。起動時間は同じ。F1 の結果として受け入れる。C の関数の呼び出しは 1 回 約 200〜2,000 ns、`mem-ref` は 1 回 約 80〜190 ns かかり、呼び出しのたびに型を解釈しているためと見ている。この改善は Phase 41〜43 で行う。表と条件は詳細設計書 §13.2。

## 3. C の関数の呼び出し

パッケージは `zilisp-ffi`。例では `(use-package :zilisp-ffi)` を実行しておく。

```lisp
(define-foreign-library libm
  (:windows "ucrtbase.dll")
  (:darwin  "libSystem.B.dylib")
  (:linux   "libm.so.6"))

(define-foreign-function (c-pow "pow" :library libm) :double
  (x :double)
  (y :double))

(c-pow 2d0 10d0) ; => 1024.0d0
```

- `define-foreign-library`：OS ごとの名前を登録する。OS の印は `*features*` と同じ `:windows`・`:darwin`・`:linux`。ライブラリは最初の呼び出しで開き、処理系が終わるまで閉じない。
- `define-foreign-function`：Lisp の関数を定義する。関数のアドレスは最初の呼び出しで調べて覚える。
- ライブラリや関数が見つからなければ、`foreign-library-error`・`foreign-function-error`（どちらも `error` の下位）を通知する。
- 名前だけのライブラリは OS の検索の規則に従う。Windows ではカレントディレクトリを検索から外す。
- `:library` は必須。省略すると定義時に `program-error`。ライブラリ名はシンボルで区別し、再定義すると関数の表も置き換える。既存の関数も次の呼び出しで解決し直す。以前のライブラリは閉じない。
- Windows でディレクトリを含むパスは絶対パスに直し、依存 DLL の検索にはそのディレクトリも使う。libc なしの Linux では、ライブラリを開く時点で `zilisp:unimplemented` を通知する。

### 3.1 型

| 型 | Lisp の値 | 備考 |
|---|---|---|
| `:int8`〜`:int64`、`:uint8`〜`:uint64` | 整数 | 範囲外は type-error |
| `:int`・`:uint`・`:long`・`:ulong`・`:size` | 整数 | `:long` は Windows で 32 ビット、ほかは 64 ビット |
| `:float`・`:double` | `single-float`・`double-float` | 自動の変換はしない |
| `:boolean` | `NIL` とそれ以外 | C の `int` |
| `:pointer` | `foreign-pointer`（外部メモリは段 3） | NULL は `(null-pointer)` |
| `:string` | 文字列 | 引数だけ。UTF-8・NUL 終端の複製を渡し、呼び出しの後に解放する |
| `:wide-string` | 文字列 | 引数だけ。UTF-16・NUL 終端（Windows の API 用） |
| `:void` | 値を 0 個返す | 戻り値だけ |

- 文字列の途中に NUL があればエラーにする。
- C が返す文字列は `:pointer` で受け、`(foreign-string ポインタ &key length encoding)` で複製する。C のメモリを誰が解放するかは関数ごとに違うため、自動では変換しない。
- `:encoding` は `:utf-8`（既定）または `:utf-16`。長さを省略すると NUL の手前まで、`:length` を指定するとその数の符号単位（UTF-8 はバイト、UTF-16 は 16 ビット単位）を複製する。NULL や不正な符号列はエラー。読み取れる範囲は呼び出し側が保証する。
- ポインタは `#<FOREIGN-POINTER #x0>` のように印字する。`eql` と `equal` は同じオブジェクトのときだけ真。アドレスは `pointer-address` で整数として取得し、NULL は `null-pointer-p` で判定する。
- 引数の個数の誤りは `program-error`、型の違いと整数の範囲外は `type-error`。17 個以上の引数は定義時に拒否する。
- 対象外：構造体の値渡し、可変長引数の関数、`long double`、ベクトル型。定義の時点でエラーにする。

### 3.2 呼び出しの方法

引数を 64 ビットの値の並びに直し、「整数のレジスタ」「浮動小数のレジスタ」「スタック」に置いてから、決まった形の関数の型で呼ぶ。引数は 16 個まで。スタックの領域は、必要な数（0・4・16 個）に合わせた型を選ぶ。

| 対象 | レジスタ | スタック |
|---|---|---|
| Linux x86-64（SysV） | 整数 6 個と浮動小数 8 個を、互いに独立に割り当てる（`double` 2 個の `pow` だけ確かめた） | 8 バイトずつ |
| Linux AArch64（AAPCS64） | 整数 8 個と浮動小数 8 個を、互いに独立に割り当てる | 8 バイトずつ |
| macOS AArch64 | 同上 | 型の大きさと境界に合わせて位置を決める。全体は 16 バイトにそろえる |
| Windows x86-64 | 先頭の 4 個は位置で決まる。整数と浮動小数の組み合わせ 16 通りの型を、コンパイル時に作る | 8 バイトずつ |

- 整数の引数は、符号の有無に従って 64 ビットに広げてから置く（macOS は呼び出す側が 32 ビットに広げる決まりで、これを満たす）。
- `:float` は `double` に変換せず、32 ビットの並びをレジスタの下位に置く。
- 戻り値は整数・`double`・`float`・なしの 4 種類。整数は型の幅だけを取り出してから符号を広げる（上位のビットは信用しない）。
- 決まった形の関数の型で正しく渡せない組み合わせが試験で見つかったら、その ABI だけ、アセンブリの小さな入口に置き換える。
- 呼び出しの直後に `errno`（Windows は `GetLastError`）を保存する。`(last-foreign-error)` で読む。
- VM とネイティブのコードは同じ関数を通る。ネイティブのコードから直接呼ぶ最適化は Phase 43 で検討する。

### 3.3 コールバック

```lisp
(define-foreign-callback compare-ints :int ((a :pointer) (b :pointer))
  (- (mem-ref a :int) (mem-ref b :int)))

(callback-pointer 'compare-ints) ; C に渡すポインタ
```

**入口**
- 実行できるメモリを作らず、コンパイル時に用意した 64 個の登録枠を割り当てる。足りなければエラーにする。
- 入口は ABI ごとの小さなアセンブリで、引数のレジスタをすべて保存してから共通の処理に渡す。共通の処理は、登録した型に従って、保存した領域とスタックから引数を取り出す。戻り値は型に合うレジスタに置く。
- 同じ名前で再定義すると、C が保持しているポインタも新しい定義を呼ぶ。C 側の宣言と型を合わせておく。
- 引数は 8 個まで。`:string`・`:wide-string` は引数にも戻り値にも使えない。文字列は `:pointer` で受けて `foreign-string` で複製する。

**境界と脱出**
- C の関数を呼ぶたびに「FFI の境界」を制御スタックに積む。境界は、異常の記録を 1 つずつ持つ（入れ子の呼び出しで混ざらない）。
- 本体から境界の外への脱出（`return-from`・`go`・`throw`・restart・処理されないエラー）は、進行中の脱出の記録を変える前（`Thread.startTransfer` の初め）に検出する。境界の内側の `unwind-protect` の後始末は実行する。境界に着いたら異常を記録し、型に合う 0 を C に返す。C の関数が戻った後に `control-error` を通知する。
- 異常または終了を記録した後、同じ C の呼び出しから再びコールバックされても、本体を実行せず 0 を返す。
- `exit` は、境界の内側の後始末を実行し、C の関数が戻った後に終了を続ける。`:abort t` はその場で終わる。

**受け付ける呼び出し**
- 受け付けるのは、C の関数を呼んでいる間の、同じスレッド・同じスタックからの呼び出しだけ。境界は TLS に登録し、入口ではヒープや登録枠より先に TLS を見る。
- 別のスレッドからの呼び出し、C の関数を呼んでいないときの呼び出し、別のスタックに切り替えた呼び出し（スタックの範囲で判定）では、Lisp のヒープに触れずに、説明を標準エラー出力に書いて処理系を止める。
- 退避した多値、コールバックの関数、変換の途中の引数は、GC のルートに含める。

### 3.4 Lisp のオブジェクトを C に渡す

- アドレスは渡さない。`(make-handle obj)` が、表の番号と世代番号の組を 64 ビットの整数で返す。`(handle-value h)` で取り出し、`(free-handle h)` で解放する。解放した handle の使用はエラーになる。
- 解放までは GC が対象を保持する。`free-handle` は NIL を返す。不正な値や解放済みの番号には `simple-error` を通知する。
- libc のない Linux ではコールバックと handle の操作は `zilisp:unimplemented` を通知する。
- handle と外部メモリの表は、世代番号が 32 ビット符号なし整数の上限に達した枠を、解放後は再利用しない。
- 詳細設計書 §3.6 の `with-borrowed-buffer`（配列の中身を複製せずに貸す）は、対象になる特殊化配列ができる Phase 42 で作る。それまでは外部メモリに複製する。

## 4. 外部メモリ

GC のヒープの外に、数値などの生のデータだけを置く。Lisp のオブジェクトは置けない。持ち主とビューは `zilisp-ffi:foreign-memory`、ポインタは `zilisp-ffi:foreign-pointer` 型の組み込みクラスを持つ。

### 4.1 操作

```lisp
(with-foreign-memory (buf :uint8 65536)
  (setf (mem-ref buf :uint16 #x100) 42)
  (mem-ref buf :uint16 #x100))
```

| 操作 | 内容 |
|---|---|
| `(alloc-memory 型 個数 &key initial-element)` | 初期値を繰り返す。省略時は全ビットを 0 にする。個数 0 は空の領域。負数、桁あふれ、確保失敗は `foreign-memory-error` |
| `(free-memory m)` | 解放する。二重の解放はエラー |
| `(with-foreign-memory (変数 型 個数 &key initial-element) 本体…)` | 範囲を抜けるときに必ず解放する |
| `(mem-ref m 型 &optional (バイト位置 0))`、`(setf mem-ref)` | 読み書き。境界にそろっていない位置も使える |
| `(memory-view m バイト位置 バイト数)` | 一部を指すビュー。ビューのビューは、元のビューの範囲内に限る。持ち主を解放するとビューも使えなくなる。ビューの解放はエラー |
| `(copy-memory 先 元 バイト数)`、`(fill-memory m 値)` | 両方の範囲を検査して複製する（重なりも可）。埋める値は 0〜255 の整数 |
| `(memory-size m)`、`(memory-pointer m &optional (バイト位置 0))` | バイト数、C に渡すポインタ |
| `(with-lent-memory (m) 本体…)`、`(lend-memory m)`・`(return-memory m)` | C が呼び出しの後もポインタを持ち続けるときに、貸し出し中の印を付ける |
| `(foreign-memory-statistics)` | 現在のバイト数、最大バイト数、解放していない領域の数を多値で返す |

### 4.2 検査と保証の範囲

- §3.1 の固定長の型を使い、書き込みと明示した初期値は C の引数と同じ規則で検査する。`:string`・`:wide-string`・`:void` は使えない。
- C の `:pointer` 引数には持ち主・ビューも直接渡せる。空の範囲や末尾の次は渡せない。`foreign-string` は範囲内に終端がない場合、長さの指定が必要。

- 外部メモリのオブジェクトは、表の番号・世代番号・範囲を持つ。読み書きのたびに世代番号と範囲を確かめ、違反は `foreign-memory-error`（`error` の下位）にする。範囲は、アドレスを計算する前に「位置 ≦ 大きさ」「長さ ≦ 大きさ − 位置」の形で確かめる（桁あふれを起こさない）。
- `memory-pointer` が返すポインタは、持ち主の番号・世代番号・範囲を持ち続ける。解放後の使用と範囲外は、`mem-ref`・`foreign-string` でも同じに検査する。
- C の関数に渡した外部メモリは、呼び出しの間、使用中として数え、解放できない（コールバックの中での解放もエラー）。貸し出し中のものと、音・画面の出力が使っているもの（Phase 45）も同じ数え方をする。
- **保証しないもの**：C が返したポインタは範囲が分からないので、NULL だけを検査する。C の側での範囲外の読み書きと、貸し出しの印を付けずに C が持ち続けたポインタは検査できない。
- `:pointer` として領域に書き込むのはアドレスだけ。読み戻した値は C が返すポインタと同じ扱いになる。
- C が使い続ける場合に備え、GC では解放しない。処理系の終了時に残った領域と表を解放する。
- `mem-ref` の速さは、Phase 41・42 で型宣言を反映するときに改善する。

## 5. OS の機能

OS ごとの違いは `src/platform/` に置く。標準関数は CL、環境と子プロセスの関数と条件は ZILISP で公開する。CL-USER に取り込むのは `exit` と `quit` だけで、`zilisp:getenv` などは修飾して使うか利用者が取り込む。

| 分類 | 機能 |
|---|---|
| 環境 | `getenv`・`(setf getenv)`、`command-line-arguments`、`current-directory`・`(setf current-directory)` |
| 子プロセス | `run-program`（引数はリスト。シェルを通さない。標準入出力の受け渡し、終了コード、時間制限） |
| 標準の関数 | `machine-type`・`machine-version`・`machine-instance`、`software-type`・`software-version`、`lisp-implementation-type`・`lisp-implementation-version`、`short-site-name`・`long-site-name`、`user-homedir-pathname` |
| ソケット | TCP の接続・待ち受け・文字とバイトのストリーム。デバッガの段階 4（`debugger-requirements.ja.md` §5）と Phase 32 が使う |

- `getenv` は変数がなければ NIL。NIL の設定で削除する。空の名前、`=` や NUL を含む名前はエラー。Windows は UTF-16 で名前の大小を区別しない。空の値は OS と子では空文字列、Windows の CRT では削除扱い。
- `command-line-arguments` は `FILE` または `--script FILE` の後ろの文字列のリスト。ネイティブ版は実行ファイル名と先頭の `--gc-stress`、その直後または先頭の区切り `--` を除く。その他の起動方法では NIL。
- `current-directory` は実際の作業ディレクトリのパス名。設定時に OS と現在の束縛の `*default-pathname-defaults*` を更新する。後者だけを変更しても OS には影響しない。ホームは Windows の USERPROFILE、他は HOME の絶対パス。機種の版とサイト名は NIL。
- `(run-program program arguments &key input output error directory environment timeout)` は直接起動する。相対パスは親の作業ディレクトリを基準に絶対パスにし、`argv[0]` には指定した文字列を渡す。Windows で名前だけを指定すると、子の PATH の絶対パスだけを順に探す。PATH がなければシステムディレクトリだけを探す。末尾の空白やピリオドを含め .bat と .cmd は拒否し、.exe と .com 以外の名前には .exe を補う。`:directory` は子の作業場所。`:environment` は `(("名前" . "値") ...)` で継承した環境に追加・上書きし、先頭に `:replace` を置くと全置換する。
- 入出力は既定の NIL で空入力・出力破棄、`:inherit` で継承。入力は文字列、出力とエラーは `:string` で取得、エラーは `:output` で標準出力に合流できる。文字列は UTF-8 で、不正な出力の取得はエラー。終了コード（シグナルなら負の番号）、標準出力、標準エラーの順に返し、取得しない値は NIL。`:timeout` は秒数（非負の実数、NIL は無制限）。超過時は子を終了・回収し `zilisp:program-timeout` を通知する。終了させるのは直接起動した子だけで、その子が起動したプロセスは残る。
- `(tcp-listen port &key (host "127.0.0.1") (backlog 16) reuse-address)` は待ち受けを返す。ポート 0 は OS が選ぶ。`(tcp-local-port x)` は待ち受けと接続の自ポート、`(tcp-peer-address x)` は接続相手の数値アドレス文字列を返す。ホストは `localhost`（127.0.0.1）か IPv4・IPv6 の数値。待ち受けも `close` で閉じる。
- `(tcp-connect host port &key timeout)` と `(tcp-accept listener &key timeout)` は双方向ストリームを返す。制限時間は非負の実数秒（NIL は無制限）。`socket-error` は `error` の下位で、接続拒否は `connection-refused-error`、時間切れは `timeout-error`。いずれも ZILISP で公開する。
- 要素型は T。文字（UTF-8）とバイトが入力位置を共有し、列は文字列なら文字、整数ベクタならバイトで扱う。出力は 64 KiB 到達時、`force-output`、`finish-output`、通常の `close` で送る。入力待ちでは送らない。`(close stream :abort t)`、GC、処理系の終了では残りを破棄して閉じる。不正な UTF-8 の文字入力は `stream-error`。
- `(zilisp:tcp-shutdown-output stream)` は残りの出力を送って送信側だけを閉じる。繰り返し呼んでも T を返し、受信は続けられる。開いた TCP 接続以外には `socket-error` を通知する。
- 相手から EOF を受け取った後も応答を送れる。相手が接続を閉じた場合も、OS が送信の失敗を知らせるまでは書き込みが成功することがある。送信の失敗とそれ以降の書き込み、自分の送信終了後の書き込みは `stream-error`。送信の失敗を通知した後も `close` で閉じられる。

## 6. ロード

### 6.1 標準の機能

- Reader は機能式を `KEYWORD` パッケージで読み、その都度 `*features*` のシンボルと同一性で比べる。`#+cl-user::foo` も使える。リスト以外の値は判定時にエラーになる。ネイティブでは、同じファイルの読み取りに効く変更は `eval-when` の `:compile-toplevel` に書く。
- `load` は `*default-pathname-defaults*` と併合した名前と実際の絶対パスを `*load-pathname*`・`*load-truename*` に束縛する。ストリームは現在位置から読み、標準入力や文字列などファイル名がない場合は両方とも `nil`。入れ子やエラーでも束縛を戻す。`:verbose`・`:print` の既定値は `*load-verbose*`・`*load-print*`（初期値はともに `nil`）。
- `provide` と `require` は名前を文字列にして `*modules*` と `string=` で照合する。未登録なら `require` は第 2 引数のファイルだけを順に読み、登録はファイル内の `provide` に任せる。省略時は同名の ASDF システムをロードして登録し、見つからなければエラーにする。
- `compile-file` は本書の範囲に含めない。

### 6.2 最小の `asdf`

[ASDF の公開文書](https://asdf.common-lisp.dev/asdf.html)をもとに Lisp で独自に実装した。本体は初回利用時に読み込む。起動時から `(require :asdf)` は成功し、`*features*` に `:asdf` は入れない。

- `defsystem` は `:components`（`:file`・`:module`・`:static-file`）、`:depends-on`、`:serial`、`:pathname`、`:in-order-to` と `:perform` のうち `test-op`、`:version`・`:description`・`:author`・`:license` を扱う。システム定義に限り、`:licence` は `:license` の別表記として扱い、`:homepage`・`:bug-tracker`・`:source-control`・`:mailto`・`:maintainer`・`:long-name`・`:long-description` は値を読み飛ばす。ほかの指定と循環依存はエラー。名前は文字列ならそのまま、シンボルなら小文字にする。`:file` は拡張子のないパス名オブジェクトにも `.lisp` を補う。
- `find-system` は `*central-registry*`、カレントディレクトリの順に探す。第 2 引数が `nil` なら見つからないときに `nil` を返す。`x/tests` も `x.asd` から探す。`load-asd` は `ASDF-USER` で定義を読み、検索時に更新日時が変わっていれば読み直す。
- `load-system` と `compile-system` は同じ動作で、ソースの更新日時（秒）が変わったときと依存先を読み直したときに再ロードする。`test-system` は毎回 `test-op` を実行する。UIOP は `symbol-call` だけを提供する。
- `component-name`・`component-version`・`system-source-directory`・`system-relative-pathname` を提供する。教材の `system-version` は公式マニュアルに公開関数として記載がなく、提供しない。

## 7. 実装の段

| 段 | 内容 | 確かめること |
|---|---|---|
| 1 | Linux（x86-64・AArch64）の配布物を glibc の動的リンクに変える。対象と libc の指定を、本体（`build.zig`）、`native-test` が作る実行ファイル（`tools/native_test/main.zig`）、`scripts/build-release.ps1`・`build-installer.ps1`・`test-linux.ps1`、`release.yml` でそろえる | 3 つの試験が Linux で成功する。GC stress を含む。できた実行ファイルが求める glibc の版が 2.28 以下（`dlopen` は 2.34 より前では `libdl` にある） |
| 2 | ライブラリの読み込みと C の関数の呼び出し | 試験用の C のライブラリで、3 つの OS で確かめる：整数だけ 16 個、浮動小数だけ 16 個、混在、`float`、負の小さい整数の引数と戻り値、戻り値なし |
| 3 | 外部メモリ | 解放後の使用（ポインタ経由も）・二重の解放・範囲外・桁あふれ・ビュー・使用中の解放・世代番号の上限 |
| 4 | コールバックと handle | 再入と入れ子、後始末の中からの脱出、別のスレッド、浮動小数の引数と戻り値、GC stress |
| 5 | OS の機能（ソケット以外） | 3 つの OS で同じ試験 |
| 6 | ロードの標準の機能と最小の `asdf` | 教材の `asdf` の例 |
| 7 | TCP ソケット | 同じプロセスの中での接続 |
| 8 | 受け入れ | FFI・外部メモリ・OS の機能・`asdf` を使う 1 つのプログラムを 3 つの OS で動かす |

段 3 は段 2 の後、段 4 は段 3 の後に行う。段 5・6 は段 1〜4 と独立に進められる。
