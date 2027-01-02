;; C の関数を使う試験だけを分け、libc のない環境でも ffi-memory.lisp を実行できるようにする。
(defpackage :memory-call-test (:use :cl :zilisp-ffi))
(in-package :memory-call-test)
(define-foreign-library ffi-test
  (:windows "./zig-out/ffi/zilisp_ffi_test.dll")
  (:darwin "./zig-out/ffi/libzilisp_ffi_test.dylib")
  (:linux "./zig-out/ffi/libzilisp_ffi_test.so"))
(define-foreign-function (exchange "exchange_byte" :library ffi-test) :uint8
  (p :pointer) (value :uint8))
(define-foreign-function (identity-pointer "identity_pointer" :library ffi-test) :pointer
  (p :pointer))

(defun show (x) (prin1 x) (terpri))
(defmacro rejected (form)
  `(handler-case (progn ,form nil) (foreign-memory-error () t)))

;; 所有者・ビュー・ポインタのどれを渡しても同じ領域を書き換える。
(with-foreign-memory (m :uint8 3)
  (fill-memory m 7)
  (let* ((v (memory-view m 1 2)) (p (memory-pointer v 1))
         (raw (identity-pointer p)))
    (show (list (exchange m 10) (exchange v 20) (exchange p 30)
                (mem-ref m :uint8) (mem-ref m :uint8 1) (mem-ref raw :uint8)))
    (setf (mem-ref raw :uint8) 40)
    (show (mem-ref m :uint8 2))
    (show (rejected (identity-pointer (memory-view m 3 0))))))

;; 第 2 引数の変換エラーを通知した時点では、第 1 引数が使用中。
;; ハンドラから脱出した後は解放でき、古いポインタは C に渡せない。
(let* ((m (alloc-memory :uint8 2)) (p (memory-pointer m 1)))
  (show (catch 'done
          (handler-bind ((type-error (lambda (c)
                                       (declare (ignore c))
                                       (throw 'done (list (rejected (return-memory m))
                                                          (rejected (free-memory m)))))))
            (exchange p 256))))
  (show (handler-case (exchange m -1) (type-error () t)))
  (free-memory m)
  (show (list (rejected (identity-pointer p)) (rejected (identity-pointer m)))))
(show (nth-value 2 (foreign-memory-statistics)))
