;; OS の機能（docs/ffi.ja.md §5）。利用者の同名の関数と区別するため ZILISP だけで公開する。
(dolist (name '("GETENV" "COMMAND-LINE-ARGUMENTS" "CURRENT-DIRECTORY"
                "RUN-PROGRAM" "PROGRAM-TIMEOUT"))
  (export (intern name "ZILISP") "ZILISP"))

(defun zilisp:getenv (name) (zl-sys::%getenv name))
(defun (setf zilisp:getenv) (value name) (zl-sys::%getenv name value))
(defun zilisp:command-line-arguments () (zl-sys::%command-line-arguments))
(defun zilisp:current-directory () (zl-sys::%current-directory))
(defun (setf zilisp:current-directory) (value)
  (setq *default-pathname-defaults* (zl-sys::%current-directory value))
  value)

(define-condition zilisp:program-timeout (simple-condition error) ())
(defun zilisp:run-program (program arguments &key input output error directory environment timeout)
  (multiple-value-bind (code out err)
      (zl-sys::%run-program (if (stringp program) program (namestring program))
                            arguments input output error
                            directory environment timeout)
    (when (eq code :timeout)
      (error 'zilisp:program-timeout :format-control "子プロセスが制限時間を超えました: ~A"
             :format-arguments (list program)))
    (values code out err)))

(defun machine-type () (zl-sys::%os-info :machine-type))
(defun machine-version () nil)
(defun machine-instance () (zl-sys::%os-info :machine-instance))
(defun software-type () (zl-sys::%os-info :software-type))
(defun software-version () (zl-sys::%os-info :software-version))
(defun lisp-implementation-type () (zl-sys::%os-info :implementation))
(defun lisp-implementation-version () (zl-sys::%os-info :version))
(defun short-site-name () nil)
(defun long-site-name () nil)
(defun user-homedir-pathname (&optional host)
  (declare (ignore host))
  (zl-sys::%os-info :home))
