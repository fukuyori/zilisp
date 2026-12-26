(let ((a (make-hash-table)) (b (make-hash-table)))
  (setf (gethash :key a) a (gethash :key b) b)
  (equalp a b))
