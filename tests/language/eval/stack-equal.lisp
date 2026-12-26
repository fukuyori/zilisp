(let ((a (list nil)) (b (list nil)))
  (setf (car a) a (car b) b)
  (equal a b))
