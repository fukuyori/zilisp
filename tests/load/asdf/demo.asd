(unless (eq *package* (find-package :asdf-user)) (error "ASDF-USER"))
(defsystem "demo" :version "1.2.3" :description "demo" :author "a" :license "MIT"
  :depends-on (:base) :pathname "src"
  :components ((:file :last :depends-on (:parts))
               (:module :parts :serial t :components ((:file :one) (:file "two")))
               (:static-file "notes.txt"))
  :in-order-to ((test-op (test-op "demo/tests"))))
(defsystem "demo/tests" :depends-on ("demo")
  :homepage "https://example.org/demo"
  :bug-tracker "https://example.org/demo/issues"
  :source-control (:git "https://example.org/demo.git")
  :mailto "demo@example.org" :maintainer "Demo Team" :licence "MIT"
  :long-name "Demo tests" :long-description "Tests for the demo system."
  :perform (test-op (o c) (declare (ignore o c)) (uiop:symbol-call :cl-user :run-demo)))
