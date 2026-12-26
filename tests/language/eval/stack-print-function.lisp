(defstruct (recursive-print
            (:print-function (lambda (x s depth)
                               (declare (ignore depth))
                               (format s "~A" x)))))
(prin1-to-string (make-recursive-print))
