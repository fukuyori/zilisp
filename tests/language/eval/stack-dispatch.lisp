(let ((*print-pprint-dispatch* (copy-pprint-dispatch))
      (*print-pretty* t))
  (set-pprint-dispatch 'integer (lambda (s x) (write x :stream s)))
  (prin1-to-string 1))
