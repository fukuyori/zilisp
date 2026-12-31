;;;; モジュールと、組み込みの ASDF の入口。

(defvar *modules* (list "ASDF"))

(defun provide (name)
  (pushnew (string name) *modules* :test #'string=)
  t)

(defpackage :uiop (:use :cl) (:export :symbol-call))
(defun uiop:symbol-call (package name &rest args)
  (let ((symbol (find-symbol (string name) package)))
    (unless symbol (error "パッケージ ~A に ~A がありません" package name))
    (apply symbol args)))

(defpackage :asdf
  (:use :cl :uiop)
  (:export :defsystem :load-system :compile-system :test-system :test-op
           :find-system :component-version :component-name :system-source-directory
           :system-relative-pathname :load-asd :*central-registry*))
(defpackage :asdf-user (:use :cl :asdf :uiop))
(defvar asdf:*central-registry* nil)

;; 初回にだけ本体を読み、以下の入口を置き換える。以前に取得した関数も使えるようにする。
(defvar asdf::*loaded* nil)
(defun asdf::%ensure-loaded ()
  (unless asdf::*loaded*
    (let ((*package* (find-package :asdf)) (*readtable* (copy-readtable nil))
          (*read-base* 10) (*read-suppress* nil))
      (with-input-from-string (stream (zl-sys::%asdf-source))
        (loop
          (let ((form (read stream nil stream)))
            (when (eq form stream) (return))
            (eval form)))))
    (setq asdf::*loaded* t)))

(defmacro asdf:defsystem (&whole form &rest options)
  (declare (ignore options))
  (asdf::%ensure-loaded)
  (macroexpand-1 form))

(dolist (name '(asdf:load-system asdf:compile-system asdf:test-system
                asdf:find-system asdf:component-version asdf:component-name
                asdf:system-source-directory asdf:system-relative-pathname asdf:load-asd))
  (let ((entry name))
    (setf (symbol-function entry)
          (lambda (&rest args)
            (asdf::%ensure-loaded)
            (apply entry args)))))

(defvar zl-sys::*requiring* nil)
(defun require (name &optional (files nil supplied-p))
  (let ((module (string name)) (before *modules*))
    (unless (member module before :test #'string=)
      (when (member module zl-sys::*requiring* :test #'string=)
        (error "REQUIRE の依存関係が循環しています ~A" module))
      (let ((zl-sys::*requiring* (cons module zl-sys::*requiring*)))
        (if supplied-p
            (dolist (file (if (listp files) files (list files))) (load file))
            (progn
              (asdf:load-system (if (symbolp name) name module))
              (provide module)))))
    (set-difference *modules* before :test #'string=)))
