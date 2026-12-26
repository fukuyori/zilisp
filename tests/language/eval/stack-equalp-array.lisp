(let ((a (vector nil)) (b (vector nil)))
  (setf (aref a 0) a (aref b 0) b)
  (equalp a b))
