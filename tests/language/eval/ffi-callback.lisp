;; C からの再入と handle。VM と生成した実行ファイルで同じ試験を行う。
(defpackage :callback-test (:use :cl :zilisp-ffi))
(in-package :callback-test)
(define-foreign-library ffi-test
  (:windows "./zig-out/ffi/zilisp_ffi_test.dll")
  (:darwin "./zig-out/ffi/libzilisp_ffi_test.dylib")
  (:linux "./zig-out/ffi/libzilisp_ffi_test.so"))
(define-foreign-function (run "run_callback" :library ffi-test) :int (fn :pointer))
(define-foreign-function (twice "run_twice" :library ffi-test) :void (fn :pointer))
(define-foreign-function (returned-zero "returned_zero" :library ffi-test) :boolean)
(define-foreign-function (other-thread "other_thread" :library ffi-test) :void (fn :pointer))
(define-foreign-function (executable "test_executable" :library ffi-test) :pointer)

(defun show (x) (prin1 x) (terpri))
(defmacro caught (type form)
  `(handler-case (progn ,form nil) (,type () t)))

;; 別のスレッドからの呼び出しと exit は子で試す。VM はスクリプト名の後、
;; ネイティブはコマンド行全体を引数として受け取るので末尾だけを見る。
(defparameter *mode* (car (last (zilisp:command-line-arguments))))
(define-foreign-callback stop-child :int ()
  (unwind-protect (zilisp:exit :code 42 :abort (equal *mode* "abort"))
    (princ "inner")))
(when *mode*
  (let ((fn (callback-pointer 'stop-child)))
    (if (equal *mode* "thread")
        (other-thread fn)
        (unwind-protect (twice fn)
          (when (returned-zero) (princ "outer")))))
  (zilisp:exit :code 99))

(defun child (mode)
  (zilisp:run-program (foreign-string (executable) #+windows :encoding #+windows :utf-16)
                      (list "--script" "tests/language/eval/ffi-callback.lisp" mode)
                      :output :string :error :string))
(multiple-value-bind (code out err) (child "thread")
  (show (list code out (not (null (search "zilisp: invalid foreign callback" err))))))
(show (multiple-value-list (child "exit")))
(show (multiple-value-list (child "abort")))

(show (list (find-symbol "DEFINE-FOREIGN-CALLBACK" :cl-user)
            (find-symbol "CALLBACK-POINTER" :cl-user)
            (find-symbol "MAKE-HANDLE" :cl-user)
            (find-symbol "HANDLE-VALUE" :cl-user)
            (find-symbol "FREE-HANDLE" :cl-user)))
(show (caught simple-error (callback-pointer 'unknown)))
(dolist (form '((define-foreign-callback bad :string () nil)
                (define-foreign-callback bad :wide-string () nil)
                (define-foreign-callback bad :void ((x :string)) nil)
                (define-foreign-callback bad :void ((x :wide-string)) nil)
                (define-foreign-callback bad :void ((x :void)) nil)
                (define-foreign-callback bad :void ((x :struct)) nil)
                (define-foreign-callback bad :void
                  ((a :int) (b :int) (c :int) (d :int) (e :int)
                   (f :int) (g :int) (h :int) (i :int)) nil)))
  (assert (caught program-error (eval form))))

;; 先に変換した倍精度の値や大きな整数が、次の引数を作るときに回収されないこと。
(define-foreign-function (mixed "callback_mixed" :library ffi-test) :double (fn :pointer))
(define-foreign-function (reals "callback_reals" :library ffi-test) :float (fn :pointer))
(define-foreign-function (integers "callback_integers" :library ffi-test) :int (fn :pointer))
(define-foreign-callback check-mixed :double
    ((a :float) (b :int8) (c :double) (d :uint64)
     (e :int16) (f :float) (g :double) (h :pointer))
  (assert (equal (list a b c d e f g (foreign-string h))
                 '(1.5 -127 3.25d0 18446744073709551615 -2345 6.75 7.125d0 "日本🍋")))
  (values (+ c g) (list d)))
(define-foreign-callback check-reals :float
    ((a :float) (b :double) (c :float) (d :double)
     (e :float) (f :double) (g :float) (h :double))
  (assert (equal (list a b c d e f g h) '(1.5 2.5d0 3.5 4.5d0 5.5 6.5d0 7.5 8.5d0)))
  (- a g))
(define-foreign-callback check-integers :int8
    ((a :int64) (b :uint) (c :boolean) (d :boolean)
     (e :long) (f :ulong) (g :int8) (h :uint16))
  (assert (equal (list a b c d e f g h) '(-9223372036854775808 4294967295 nil t -5 6 -7 65535)))
  -123)
(show (list (eql 10.375d0 (mixed (callback-pointer 'check-mixed)))
            (eql -6.0 (reals (callback-pointer 'check-reals)))
            (integers (callback-pointer 'check-integers))))
(define-foreign-function (call-void "callback_void" :library ffi-test) :void (fn :pointer))
(let ((seen nil))
  (define-foreign-callback no-result :void () (setq seen t) (values))
  (show (list (multiple-value-list (call-void (callback-pointer 'no-result))) seen)))

;; 登録したクロージャと、C が持ち続けるポインタ。再定義後も同じ入口を使う。
(define-foreign-function (remember "remember_callback" :library ffi-test) :void (fn :pointer))
(define-foreign-function (run-saved "run_saved" :library ffi-test) :int)
(let ((data (list 17)))
  (define-foreign-callback saved :int () (car data)))
(remember (callback-pointer 'saved))
(show (run-saved))
(define-foreign-callback saved :int () 29)
(show (run-saved))

;; C に渡すのは整数だけ。表の枠が再利用された後も、古い handle を拒否する。
(define-foreign-function (pass-handle "callback_handle" :library ffi-test) :uint64
  (fn :pointer) (h :uint64))
(define-foreign-callback change :uint64 ((h :uint64))
  (incf (car (handle-value h)))
  h)
(let ((h (make-handle (list 41))))
  (show (list (typep h '(unsigned-byte 64))
              (= h (pass-handle (callback-pointer 'change) h))
              (handle-value h) (free-handle h)))
  (let ((h2 (make-handle nil)))
    (show (list (/= h h2) (caught simple-error (handle-value h))
                (caught simple-error (free-handle h)) (handle-value h2)))
    (free-handle h2)))
(dolist (h '(-1 0 18446744073709551615 18446744073709551616))
  (assert (and (caught error (handle-value h)) (caught error (free-handle h)))))

;; 同じ領域のビューやポインタを渡しても、呼び出し中は持ち主を解放できない。
(define-foreign-function (pass-pointer "callback_pointer" :library ffi-test) :pointer
  (fn :pointer) (p :pointer))
(with-foreign-memory (owner :int 2 :initial-element 42)
  (define-foreign-callback held :pointer ((p :pointer))
    (assert (caught foreign-memory-error (free-memory owner)))
    p)
  (dolist (m (list owner (memory-view owner 4 4) (memory-pointer owner 4)))
    (assert (= 42 (mem-ref (pass-pointer (callback-pointer 'held) m) :int)))))
(show (nth-value 2 (foreign-memory-statistics)))

;; qsort の比較関数。C のポインタから要素を読む。
(define-foreign-library libc
  (:windows "ucrtbase.dll") (:darwin "libSystem.B.dylib") (:linux "libc.so.6"))
(define-foreign-function (qsort "qsort" :library libc) :void
  (base :pointer) (count :size) (width :size) (compare :pointer))
(define-foreign-callback compare-ints :int ((a :pointer) (b :pointer))
  (signum (- (mem-ref a :int) (mem-ref b :int))))
(with-foreign-memory (buf :int 5)
  (loop for x in '(3 -7 0 3 2) for i from 0 by 4 do (setf (mem-ref buf :int i) x))
  (qsort buf 5 4 (callback-pointer 'compare-ints))
  (show (loop for i from 0 below 20 by 4 collect (mem-ref buf :int i))))

;; 境界内に脱出先があれば通常どおり。内側の C 呼び出しの異常は外側に残さない。
(define-foreign-callback local-exit :int ()
  (catch 'local (throw 'local 39)))
(define-foreign-callback fail :int () (error "callback"))
(define-foreign-callback nested :int ()
  (let ((data (list 3)))
    (handler-case (run (callback-pointer 'fail))
      (control-error () (+ (car data) (run (callback-pointer 'local-exit)))))))
(show (run (callback-pointer 'nested)))

;; 非局所脱出を C で止める。後始末を行い、2 回目の本体は実行しない。
(defvar *events* nil)
(define-foreign-callback escape :int ()
  (push :body *events*)
  (unwind-protect (throw 'out :escaped) (push :cleanup *events*)))
(show (catch 'out
        (handler-case (twice (callback-pointer 'escape))
          (control-error () (list (returned-zero) *events*)))))
(show (block outside
        (define-foreign-callback leave-block :int () (return-from outside nil))
        (caught control-error (run (callback-pointer 'leave-block)))))
(show (block result
        (tagbody
          (define-foreign-callback jump :int () (go outside))
          (return-from result (caught control-error (run (callback-pointer 'jump))))
         outside)
        nil))
(define-foreign-callback use-restart :int () (invoke-restart 'outside))
(show (restart-case (caught control-error (run (callback-pointer 'use-restart)))
        (outside () nil)))
(define-foreign-callback bad-result :int () 4294967296)
(show (caught control-error (run (callback-pointer 'bad-result))))

;; 浮動小数の戻り値でも、型の誤りとその後の呼び出しで C に 0 が届く。
(define-foreign-function (two-reals "run_two_reals" :library ffi-test) :void
  (first :pointer) (second :pointer))
(define-foreign-callback wrong-float :float () 2d0)
(define-foreign-callback skipped :double () 3d0)
(show (and (caught control-error (two-reals (callback-pointer 'wrong-float)
                                            (callback-pointer 'skipped)))
           (returned-zero)))

;; 外側の throw の後始末から C を呼ぶ。内側の後始末がさらに外へ脱出しても、
;; control-error を受け止めれば、中断していた元の throw とその多値が残る。
(define-foreign-callback cleanup :int ()
  (unwind-protect (throw 'out :first) (throw 'out :second)))
(show (multiple-value-list
       (catch 'out
         (unwind-protect (throw 'out (values (list 1) (list 2)))
           (assert (caught control-error (run (callback-pointer 'cleanup))))))))
(show (run-saved))
