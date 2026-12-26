(defun again (s)
  (pprint-logical-block (s nil) (again s)))
(with-output-to-string (s) (again s))
