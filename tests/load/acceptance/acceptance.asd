(defsystem "acceptance"
  :pathname "src"
  :components ((:file "service" :depends-on ("memory"))
               (:file "memory" :depends-on ("package"))
               (:file "package")))
