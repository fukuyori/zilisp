(define-condition recursive-report (error) ()
  (:report (lambda (x s) (format s "~A" x))))
(princ-to-string (make-condition 'recursive-report))
