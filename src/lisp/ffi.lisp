;; C の関数の定義と遅延解決（docs/ffi.ja.md §3）。VM とネイティブで共用する。
(defpackage :zilisp-ffi
  (:use :cl)
  (:export :define-foreign-library :define-foreign-function
           :define-foreign-callback :callback-pointer
           :make-handle :handle-value :free-handle
           :foreign-library-error :foreign-function-error
           :foreign-pointer :null-pointer :null-pointer-p :pointer-address
           :foreign-string :last-foreign-error
           :foreign-memory :foreign-memory-error :alloc-memory :free-memory
           :with-foreign-memory :mem-ref :memory-view :copy-memory :fill-memory
           :memory-size :memory-pointer :with-lent-memory :lend-memory
           :return-memory :foreign-memory-statistics))

(define-condition zilisp-ffi:foreign-library-error (simple-condition error) ())
(define-condition zilisp-ffi:foreign-function-error (simple-condition error) ())
(define-condition zilisp-ffi:foreign-memory-error (simple-condition error) ())

;; 名前ごとに (ファイル名 ハンドル 関数名からアドレスへの表) を持つ。
;; 再定義のときは表ごと置き換え、すでに定義した関数も次回から引き直す。
(defvar zilisp-ffi::*libraries* (make-hash-table :test 'eq))

;; --emit-zig を実行した OS と生成物を実行する OS は異なることがある。
(defun zilisp-ffi::register-library (name clauses)
  (let ((path (second (assoc #+windows :windows #+darwin :darwin #+linux :linux
                             #-(or windows darwin linux) nil clauses))))
    (setf (gethash name zilisp-ffi::*libraries*)
          (list path nil (make-hash-table :test 'equal)))
    name))

(defmacro zilisp-ffi:define-foreign-library (name &rest clauses)
  (unless (and name (symbolp name)) (error 'program-error))
  (dolist (clause clauses)
    (unless (and (consp clause) (member (car clause) '(:windows :darwin :linux))
                 (= (length clause) 2) (stringp (second clause)))
      (error 'program-error)))
  `(zilisp-ffi::register-library ',name ',clauses))

(defun zilisp-ffi::resolve (library name)
  (let ((entry (gethash library zilisp-ffi::*libraries*)))
    (unless (first entry)
      (error 'zilisp-ffi:foreign-library-error
             :format-control "この OS 用のライブラリが定義されていません: ~S" :format-arguments (list library)))
    (unless (second entry)
      (setf (second entry)
            (or (zl-sys::%ffi-open (first entry))
                (error 'zilisp-ffi:foreign-library-error
                       :format-control "ライブラリを開けません: ~S" :format-arguments (list (first entry))))))
    (or (gethash name (third entry))
        (setf (gethash name (third entry))
              (or (zl-sys::%ffi-lookup (second entry) name)
                  (error 'zilisp-ffi:foreign-function-error
                         :format-control "関数 ~S がライブラリ ~S に見つかりません"
                         :format-arguments (list name library)))))))

(defmacro zilisp-ffi:define-foreign-function (spec result &rest arguments)
  (unless (and (consp spec) (= (length spec) 4)
               (first spec) (symbolp (first spec)) (stringp (second spec))
               (eq (third spec) :library) (fourth spec) (symbolp (fourth spec)))
    (error 'program-error))
  (dolist (arg arguments)
    (unless (and (consp arg) (= (length arg) 2) (symbolp (first arg))
                 (not (member (first arg) '(&optional &rest &key &allow-other-keys &aux &body &whole &environment))))
      (error 'program-error)))
  (let ((params (mapcar #'first arguments))
        (signature (cons result (mapcar #'second arguments))))
    `(progn
       (zl-sys::%ffi-check ',signature)
       (defun ,(first spec) ,params
         (zl-sys::%ffi-call (zilisp-ffi::resolve ',(fourth spec) ,(second spec))
                            ',signature ,@params)))))

;; 呼び出し時に名前から関数を探さず、定義した環境を閉じ込めた関数を登録する。
(defmacro zilisp-ffi:define-foreign-callback (name result arguments &body body)
  (unless (and name (symbolp name) (listp arguments)) (error 'program-error))
  (dolist (arg arguments)
    (unless (and (consp arg) (= (length arg) 2) (symbolp (first arg))
                 (not (member (first arg) '(&optional &rest &key &allow-other-keys &aux &body &whole &environment))))
      (error 'program-error)))
  `(zl-sys::%ffi-callback ',name ',(cons result (mapcar #'second arguments))
                          (function (lambda ,(mapcar #'first arguments) ,@body))))

(defun zilisp-ffi:callback-pointer (name) (zl-sys::%ffi-callback-pointer name))
(defun zilisp-ffi:make-handle (obj) (zl-sys::%ffi-make-handle obj))
(defun zilisp-ffi:handle-value (h) (zl-sys::%ffi-handle-value h))
(defun zilisp-ffi:free-handle (h) (zl-sys::%ffi-free-handle h))

;; パッケージの作成後に、clos.lisp と同じ形式で組み込みクラスを登録する。
(dolist (name '(zilisp-ffi:foreign-pointer zilisp-ffi:foreign-memory))
  (setf (get name 'zl-sys::%builtin-class)
        (vector name (list name t) '(t) nil nil nil nil nil 0)))

(defun zilisp-ffi:null-pointer () (zl-sys::%ffi-null))
(defun zilisp-ffi:pointer-address (pointer) (zl-sys::%ffi-address pointer))
(defun zilisp-ffi:null-pointer-p (pointer) (zerop (zilisp-ffi:pointer-address pointer)))
(defun zilisp-ffi:last-foreign-error () (zl-sys::%ffi-error))
(defun zilisp-ffi:foreign-string (pointer &key length (encoding :utf-8))
  (zl-sys::%ffi-string pointer length encoding))

;; 省略時は型によらず全ビットを 0 にする。明示した NIL も値として検査する。
(defun zilisp-ffi:alloc-memory (type count &key (initial-element nil supplied))
  (if supplied
      (zl-sys::%ffi-alloc type count initial-element)
      (zl-sys::%ffi-alloc type count)))
(defun zilisp-ffi:free-memory (m) (zl-sys::%ffi-free m))

(defmacro zilisp-ffi:with-foreign-memory ((var type count &rest options) &body body)
  (let ((owner (gensym)))
    `(let ((,owner (zilisp-ffi:alloc-memory ,type ,count ,@options)))
       (unwind-protect (let ((,var ,owner)) ,@body)
         (zilisp-ffi:free-memory ,owner)))))

(defun zilisp-ffi:mem-ref (m type &optional (offset 0))
  (zl-sys::%ffi-ref m type offset))
(defun (setf zilisp-ffi:mem-ref) (value m type &optional (offset 0))
  (zl-sys::%ffi-set m type offset value))
(defun zilisp-ffi:memory-view (m offset length) (zl-sys::%ffi-view m offset length))
(defun zilisp-ffi:copy-memory (dest src length) (zl-sys::%ffi-copy dest src length))
(defun zilisp-ffi:fill-memory (m byte) (zl-sys::%ffi-fill m byte))
(defun zilisp-ffi:memory-size (m) (zl-sys::%ffi-size m))
(defun zilisp-ffi:memory-pointer (m &optional (offset 0)) (zl-sys::%ffi-pointer m offset))
(defun zilisp-ffi:lend-memory (m) (zl-sys::%ffi-lend m))
(defun zilisp-ffi:return-memory (m) (zl-sys::%ffi-return m))
(defun zilisp-ffi:foreign-memory-statistics () (zl-sys::%ffi-statistics))

(defmacro zilisp-ffi:with-lent-memory ((m) &body body)
  (let ((saved (gensym)))
    `(let ((,saved ,m))
       (zilisp-ffi:lend-memory ,saved)
       (unwind-protect (locally ,@body)
         (zilisp-ffi:return-memory ,saved)))))
