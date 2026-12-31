(record-load-names)
(load "load-inner.lsp")
(handler-case (load "load-bad.lsp")
  (error () (record-load-names)))
