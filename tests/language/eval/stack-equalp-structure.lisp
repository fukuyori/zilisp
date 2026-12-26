(defstruct node link)
(let ((a (make-node)) (b (make-node)))
  (setf (node-link a) a (node-link b) b)
  (equalp a b))
