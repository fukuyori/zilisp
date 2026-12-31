(defsystem "x"
  :perform (test-op (o c) (declare (ignore o c)) (symbol-call :cl-user :run-demo)))
