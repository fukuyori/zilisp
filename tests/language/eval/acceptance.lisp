;; Phase 31。子プロセスから得た数列を TCP で送り、二乗和を求める。
(defpackage :acceptance-client (:use :cl :zilisp-ffi))
(in-package :acceptance-client)

(require :asdf)
(push #p"tests/load/acceptance/" asdf:*central-registry*)
(asdf:load-system "acceptance")

;; この部分は native-test で入口のファイルと一緒にコンパイルする。
(define-foreign-library client-lib
  (:windows "./zig-out/ffi/zilisp_ffi_test.dll")
  (:darwin "./zig-out/ffi/libzilisp_ffi_test.dylib")
  (:linux "./zig-out/ffi/libzilisp_ffi_test.so"))

(define-foreign-function (apply-to-byte "callback_pointer" :library client-lib)
    :pointer
  (fn :pointer) (p :pointer))

(define-foreign-callback square-byte :pointer ((p :pointer))
  (let ((x (mem-ref p :uint8)))
    (setf (mem-ref p :uint8) (* x x)))
  p)

(defun square-digits (buffer)
  (let ((fn (callback-pointer 'square-byte)))
    (dotimes (i (memory-size buffer))
      (apply-to-byte fn (memory-pointer buffer i)))))

;; パッケージは実行時にロードするので、名前から入口を引く。
(multiple-value-bind (request reply bounds release)
    (uiop:symbol-call :acceptance :run "3045" #'square-digits)
  ;; 1. 子が環境変数の値に | を付けた要求。
  (format t "request ~a~%" request)
  ;; 2. 応答は 4 桁と、3² + 0² + 4² + 5² = 50。
  (format t "reply ~a~%" reply)
  ;; 3. 末尾の次のバイトの読み取り、書き込みの順。
  (format t "bounds ~a ~a~%" (first bounds) (second bounds))
  ;; 4. 解放後の読み取り、二重解放の順。
  (format t "release ~a ~a~%" (first release) (second release)))
