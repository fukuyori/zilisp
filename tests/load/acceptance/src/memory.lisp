(in-package :acceptance)

(define-foreign-library service-lib
  (:windows "./zig-out/ffi/zilisp_ffi_test.dll")
  (:darwin "./zig-out/ffi/libzilisp_ffi_test.dylib")
  (:linux "./zig-out/ffi/libzilisp_ffi_test.so"))

(define-foreign-function (exchange "exchange_byte" :library service-lib) :uint8
  (p :pointer) (value :uint8))

;; 検査は所有者に対して行う。C に範囲外や解放後のポインタを渡さない。
(defmacro memory-condition (form)
  `(handler-case (progn ,form :accepted)
     (foreign-memory-error (c) (type-of c))))

(defun check-bounds (buffer)
  (let ((end (memory-size buffer)))
    (list (memory-condition (mem-ref buffer :uint8 end))
          (memory-condition (setf (mem-ref buffer :uint8 end) 0)))))

(defun check-release (buffer)
  (list (memory-condition (mem-ref buffer :uint8))
        (memory-condition (free-memory buffer))))

;; 数字を 1 バイトずつ格納する。二乗しても 9² = 81 まで。
(defun store-digits (buffer digits)
  (dotimes (i (length digits))
    (let ((value (digit-char-p (char digits i))))
      (assert value)
      (setf (mem-ref buffer :uint8 i) value))))

(defun take-sum (buffer)
  ;; 変換済みの値を取り出した場所は C 側で 0 に戻す。
  (let ((total 0))
    (dotimes (i (memory-size buffer) total)
      (incf total (exchange (memory-pointer buffer i) 0))
      (assert (zerop (mem-ref buffer :uint8 i))))))

(defun process-digits (digits transform)
  (let (owner total bounds)
    (with-foreign-memory (buffer :uint8 (length digits))
      (setf owner buffer)
      (store-digits buffer digits)
      (funcall transform buffer)
      (setf total (take-sum buffer)
            bounds (check-bounds buffer)))
    (values total bounds (check-release owner))))
