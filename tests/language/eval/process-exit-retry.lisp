(catch 'x (unwind-protect (exit :code 5) (throw 'x 1)))
(format t "after~%")
(exit :code 9)
