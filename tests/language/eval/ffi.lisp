;; tests/ffi/calls.c を VM とネイティブの両方から呼び出す。
(eval-when (:compile-toplevel :load-toplevel :execute) (use-package :zilisp-ffi))
(define-foreign-library ffi-test
  (:windows "./zig-out/ffi/zilisp_ffi_test.dll")
  (:darwin "./zig-out/ffi/libzilisp_ffi_test.dylib")
  (:linux "./zig-out/ffi/libzilisp_ffi_test.so"))

(defun show (x) (prin1 x) (terpri))
(define-foreign-function (c-integers "integers" :library ffi-test) :int
  (a :int) (b :int) (c :int) (d :int) (e :int) (f :int) (g :int) (h :int)
  (i :int) (j :int) (k :int) (l :int) (m :int) (n :int) (o :int) (p :int))
(show (c-integers 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16))

(define-foreign-function (c-reals "reals" :library ffi-test) :double
  (a :double) (b :double) (c :double) (d :double)
  (e :double) (f :double) (g :double) (h :double)
  (i :float) (j :float) (k :float) (l :float)
  (m :float) (n :float) (o :float) (p :float))
(show (eql 1564d0 (c-reals 1.5d0 2.5d0 3.5d0 4.5d0 5.5d0 6.5d0 7.5d0 8.5d0
                          9.5 10.5 11.5 12.5 13.5 14.5 15.5 16.5)))

(define-foreign-function (c-mixed "mixed" :library ffi-test) :double
  (a :float) (b :int) (c :double) (d :int) (e :double) (f :int) (g :float) (h :int)
  (i :double) (j :int) (k :double) (l :int) (m :float) (n :int) (o :double) (p :int))
(show (eql 1496d0 (c-mixed 1.0 2 3d0 4 5d0 6 7.0 8 9d0 10 11d0 12 13.0 14 15d0 16)))

(define-foreign-function (c-packed "packed" :library ffi-test) :float
  (a :int) (b :int) (c :int) (d :int) (e :int) (f :int) (g :int) (h :int)
  (i :int8) (j :int16) (k :int32) (l :float) (m :int8) (n :int16) (o :int32) (p :float))
(show (eql -3379874.0 (c-packed 1 2 3 4 5 6 7 8 -9 -1010 -100011 12.5 -13 -1414 -150015 16.5)))

(define-foreign-function (c-small "small" :library ffi-test) :int8 (x :int8))
(define-foreign-function (c-short "short_int" :library ffi-test) :int16 (x :int16))
(define-foreign-function (c-dirty "dirty" :library ffi-test) :int8)
(define-foreign-function (c-i64 "signed64" :library ffi-test) :int64 (x :int64))
(define-foreign-function (c-u64 "unsigned64" :library ffi-test) :uint64 (x :uint64))
(define-foreign-function (c-uint "unsigned_int" :library ffi-test) :uint (x :uint))
(define-foreign-function (c-long "long_sum" :library ffi-test) :ulong (x :long) (y :ulong))
(define-foreign-function (c-sizes "sizes" :library ffi-test) :size
  (a :uint8) (b :uint16) (c :uint32) (d :size))
(define-foreign-function (c-not "negate" :library ffi-test) :boolean (x :boolean))
(show (list (c-small -128) (c-short -32768) (c-dirty)))
(show (list (c-i64 -9223372036854775808) (c-i64 9223372036854775807)
            (c-u64 18446744073709551615)))
(show (list (c-uint 4294967295) (c-long -7 49) (c-sizes 255 65535 4294967295 1)))
(show (list (c-not nil) (c-not t) (c-not 0)))

(define-foreign-function (c-ptr "identity_pointer" :library ffi-test) :pointer (p :pointer))
(define-foreign-function (c-narrow "narrow" :library ffi-test) :pointer (s :string))
(define-foreign-function (c-wide "wide" :library ffi-test) :pointer (s :wide-string))
(show (null-pointer))
(show (list (null-pointer-p (c-ptr (null-pointer))) (pointer-address (null-pointer))
            (typep (null-pointer) 'foreign-pointer)))
(let* ((p (c-narrow "日本🍋")) (q (c-ptr p)))
  (show (list (null-pointer-p p) (= (pointer-address p) (pointer-address q))
              (eql p p) (equal p p) (eql p q) (equal p q)))
  (show (list (foreign-string q) (foreign-string p :encoding :utf-8 :length 3))))
(let ((p (c-wide "日本🍋")))
  (show (list (foreign-string p :encoding :utf-16)
              (foreign-string p :length 1 :encoding :utf-16))))

(define-foreign-function (c-set-error "set_error_code" :library ffi-test) :void
  (a :string) (b :wide-string) (code :int))
(show (multiple-value-list (c-set-error "日本🍋" "日本🍋" 1234)))
(show (last-foreign-error))

;; 引数の変換中にエラーから脱出し、その後も同じ関数を使えること。
(defmacro caught (type form)
  `(handler-case (progn ,form nil) (,type () t)))
(show (list (caught type-error (c-mixed 1d0 2 3d0 4 5d0 6 7.0 8 9d0 10 11d0 12 13.0 14 15d0 16))
            (caught type-error (c-mixed 1.0 2 3.0 4 5d0 6 7.0 8 9d0 10 11d0 12 13.0 14 15d0 16))))
(show (list (caught type-error (c-set-error "日本🍋" "日本🍋" nil))
            (caught type-error (c-set-error "日本🍋" 1 2))
            (caught type-error (c-ptr 0))
            (caught type-error (c-small 128))
            (caught type-error (c-u64 -1))
            (caught type-error (c-u64 18446744073709551616))
            (caught type-error (c-i64 -9223372036854775809))
            (caught program-error (funcall #'c-small))
            (caught program-error (funcall #'c-small 1 2))))
(c-set-error "日本🍋" "日本🍋" 5678)
(show (last-foreign-error))
(let ((s (coerce (list #\a (code-char 0) #\b) 'string)))
  (show (list (caught error (c-narrow s)) (caught error (c-wide s))
              (caught error (foreign-string (null-pointer))))))

;; 不正な型と個数は、呼び出す前に定義の時点で拒否する。
(dolist (form '((define-foreign-function (bad "bad" :library ffi-test) :string)
                (define-foreign-function (bad "bad" :library ffi-test) :wide-string)
                (define-foreign-function (bad "bad" :library ffi-test) :int (x :void))
                (define-foreign-function (bad "bad" :library ffi-test) :int (x :struct))
                (define-foreign-function (bad "bad" :library ffi-test) :int (x :varargs))
                (define-foreign-function (bad "bad" :library ffi-test) :long-double)
                (define-foreign-function (bad "bad" :library ffi-test) :vector)
                (define-foreign-function (bad "bad") :int)
                (define-foreign-function (bad "bad" :library ffi-test) :int
                  (a :int) (b :int) (c :int) (d :int) (e :int) (f :int) (g :int) (h :int)
                  (i :int) (j :int) (k :int) (l :int) (m :int) (n :int) (o :int) (p :int)
                  (q :int))))
  (show (caught error (eval form))))

;; 初回の呼び出しで解決する。再定義後は以前のアドレスを使ってはならない。
(define-foreign-function (c-missing "zilisp_no_such_function" :library ffi-test) :void)
(show (caught foreign-function-error (c-missing)))
(let ((s (c-narrow "日本🍋")) (w (c-wide "日本🍋")))
  (show (list (caught error (foreign-string s :length 1))
              (caught error (foreign-string w :encoding :utf-16 :length 3))
              (caught type-error (foreign-string s :length -1))
              (caught type-error (c-small 18446744073709551615))
              (caught error (eval '(define-foreign-function (bad "bad" :library ffi-test)
                                    :int (&rest :int)))))))
(define-foreign-library ffi-test
  (:windows "zilisp_no_such_library.dll")
  (:darwin "libzilisp_no_such_library.dylib")
  (:linux "libzilisp_no_such_library.so"))
(show (caught foreign-library-error (c-small 1)))
