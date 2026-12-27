;; 1 つの関数に展開し、Zig のコンパイル時評価の既定上限を超える例。
(defmacro sum-checked (count)
  (let ((forms nil))
    (dotimes (i count)
      (push `(incf total (handler-case (1+ ,i) (error () 0))) forms))
    `(let ((total 0)) ,@forms total)))

(format t "~D~%" (sum-checked 40))
