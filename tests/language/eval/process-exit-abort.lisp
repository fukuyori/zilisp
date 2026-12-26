(block b (unwind-protect (exit :code 5) (return-from b 1)))
(format t "after~%")

(princ "partial")
(exit :abort t)
