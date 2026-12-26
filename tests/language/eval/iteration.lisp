;; 反復（Phase 19）：tagbody・go、dolist・dotimes・do、loop、mapcar・reduce、format
;; tagbody と go（同じ関数の中のジャンプ）
(defun count-down (n)
  (let ((log nil))
    (tagbody
     top
       (when (> n 0)
         (push n log)
         (decf n)
         (go top)))
    (nreverse log)))
(print (count-down 5))

;; 別の関数から go で抜ける（実行時の脱出）。unwind-protect の cleanup も実行する
(defun call-thunk (f) (funcall f))
(let ((steps nil))
  (tagbody
     (unwind-protect
          (call-thunk (lambda () (go escaped)))
       (push 'cleanup steps))
     (push 'not-reached steps)
   escaped
     (push 'escaped steps))
  (print (reverse steps)))

;; dolist・dotimes・do
(dolist (fruit '(apple banana cherry))
  (format t "~A~%" fruit))
(dotimes (i 5)
  (format t "~A " i))
(terpri)
(print (let ((sum 0)) (dotimes (i 5 sum) (incf sum i))))
(print (dolist (x '(2 4 6 7 8)) (when (oddp x) (return x))))
(print (do ((i 0 (1+ i)) (acc nil (cons (* i i) acc))) ((= i 5) (nreverse acc))))

;; loop
(loop for i from 1 to 5 do (format t "~A " i))
(terpri)
(print (loop for x in '(3 8 2 7 5) sum x))
(print (loop for n in '(1 2 3 4 5) collect (* n 2)))
(print (loop for n from 1 to 10 when (evenp n) collect n))
(print (loop for x in '(5 3 9 1) maximize x))
(print (loop for (name . score) in '((alice . 90) (bob . 75) (carol . 82))
             when (> score 80) collect name))
(print (loop for x across #(1 2 3) for i from 0 collect (* x i)))
(print (loop with total = 0
             for x in '(1 2 3 4)
             do (incf total x)
             finally (return (list :total total))))
(print (loop for i from 1
             for sq = (* i i)
             while (< sq 50)
             collect sq))
(let ((h (make-hash-table)))
  (setf (gethash 'a h) 1)
  (print (loop for k being the hash-keys of h using (hash-value v) collect (list k v))))

;; for・with の and。初期値の参照先と更新の順序、終了時の値を調べる。
(format t "~&~S~%" (loop for a = 0 then b and b = 1 then (+ a b) repeat 8 collect a))
(format t "~S~%" (loop repeat 50 for a = 0 then b and b = 1 then (+ a b) finally (return a)))
(format t "~S~%" (let ((a 10)) (loop with a = 1 and (b c) = (list a 2) and d fixnum
                                     return (list a b c d))))
(format t "~S~%" (let ((i 9)) (loop for i from 0 and x in (list i 2) collect (list i x))))
(format t "~S~%" (loop with a of-type (integer 0 9) and b of-type double-float return (list a b)))
(format t "~S~%" (loop for x = 1 and y in nil and z = 2 finally (return (list x y z))))
(format t "~S~%" (loop for x in '(1 2) and i from 0 finally (return (list x i))))
(format t "~S~%" (loop for i from 0 and x in '(1 2) and y = i then (1+ i)
                       finally (return (list x i y))))
(format t "~S~%" (loop for x in '(1 2 3) and i below 2 finally (return (list x i))))
(format t "~S~%" (loop for x on '(1 2 3) by #'cddr and i from 0 finally (return (list x i))))
(format t "~S~%" (loop as (x y) on '(1 2) and i from 0 finally (return (list x y i))))
(format t "~S~%" (loop for (x y) (fixnum fixnum) in '((1 2) (3 4))
                       and i of-type fixnum downfrom 4 by 2 and z across "AB"
                       collect (list i x y z) into out finally (return (list out i x y z))))
(format t "~S~%" (loop for a fixnum = 4 and b = a and x across #(10 20)
                       collect (list a b x) into out finally (return (list out a b x))))
(let ((h (make-hash-table)))
  (setf (gethash 'a h) 1 (gethash 'b h) 2)
  (format t "~S~%" (loop for i from 0 and k being the hash-keys of h using (hash-value v)
                         collect (list i k v) into out finally (return (list out i k v)))))

;; mapcar・reduce・format
(print (mapcar #'+ '(1 2 3) '(10 20 30)))
(print (mapcar #'string-upcase '("apple" "banana")))
(print (reduce #'+ '(1 2 3 4) :initial-value 100))
(print (reduce #'max (mapcar #'abs '(-3 9 -12 4))))
(format t "~&~A has ~D items, ~S~%" "list" 3 "quoted")
(print (format nil "~A-~A" 'left 'right))
(terpri)
