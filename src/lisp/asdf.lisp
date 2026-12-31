;;; ASDF のうち、ソースを順にロードするための機能（docs/ffi.ja.md §6.2）
(in-package :asdf)

(defstruct component
  name version kind path depends-on children asd source-directory tests perform
  description author license)

(defvar *systems* (make-hash-table :test 'equal))
(defvar *asd-files* (make-hash-table :test 'equal))
(defvar *reading-asd* nil)
(defvar *definitions* nil)

(defun %name (x)
  (cond ((stringp x) x)
        ((symbolp x) (string-downcase x))
        (t (error "ASDF の名前は文字列かシンボルで指定します: ~S" x))))

(defun %directory (path)
  (if (pathname-name path)
      (pathname (concatenate 'string (namestring path) "/"))
      (pathname path)))

(defun %path (kind path base)
  (when (symbolp path) (setq path (%name path)))
  (merge-pathnames
   (case kind
     ((:system :module) (%directory path))
     (:file (cond ((equal (pathname-type path) "lisp") path)
                  ((pathnamep path) (if (pathname-type path) path
                                        (make-pathname :type "lisp" :defaults path)))
                  (t (concatenate 'string path ".lisp"))))
     (t path))
   base))

(defun %check-options (kind options)
  (do ((tail options (cddr tail)) (seen nil)) ((null tail))
    (let ((key (if (and (eq kind :system) (eq (car tail) :licence)) :license (car tail))))
      (unless (and (consp (cdr tail)) (not (member key seen))
                   (or (member key '(:pathname :depends-on :version :description :author :license))
                       (and (member kind '(:system :module)) (member key '(:components :serial)))
                       (and (eq kind :system)
                            (member key '(:in-order-to :perform :homepage :bug-tracker
                                          :source-control :mailto :maintainer :long-name
                                          :long-description)))))
        (error "DEFSYSTEM の ~S の指定が正しくありません: ~S" kind tail))
      (push key seen)))
  (unless (member (getf options :serial) '(nil t))
    (error "DEFSYSTEM の :serial は T か NIL で指定します"))
  (when (and (getf options :version) (not (stringp (getf options :version))))
    (error "DEFSYSTEM の :version は文字列で指定します")))

(defun %test-op-p (name)
  (member name '(test-op :test-op)))

(defun %tests (rules)
  (let ((tests nil))
    (dolist (rule rules (reverse tests))
      (unless (and (%test-op-p (car rule)) (cdr rule))
        (error "DEFSYSTEM の :in-order-to が正しくありません: ~S" rule))
      (dolist (op (cdr rule))
        (unless (and (= (length op) 2) (%test-op-p (car op)))
          (error "DEFSYSTEM の :in-order-to で扱えない操作です: ~S" op))
        (push (%name (second op)) tests)))))

;; 同じ親の子を名前で参照する。:serial では直前の子を依存先に加えると、
;; その子の依存先をたどることで前のすべての子が先に処理される。
(defun %parse-component (kind name options base)
  (%check-options kind options)
  (let* ((path (%path kind (getf options :pathname (if (eq kind :system) "" name)) base))
         (children nil))
    (dolist (spec (getf options :components))
      (unless (and (member (first spec) '(:module :file :static-file)) (cdr spec))
        (error "DEFSYSTEM のコンポーネントが正しくありません: ~S" spec))
      (let ((child (%parse-component (first spec) (%name (second spec)) (cddr spec) path)))
        (when (find (component-name child) children :key #'component-name :test #'string=)
          (error "DEFSYSTEM のコンポーネント名が重複しています: ~S" (component-name child)))
        (when (and children (getf options :serial))
          (push (component-name (car children)) (component-depends-on child)))
        (push child children)))
    (make-component :name name :kind kind :path path :children (reverse children)
                    :depends-on (mapcar #'%name (getf options :depends-on))
                    :version (getf options :version)
                    :description (getf options :description)
                    :author (getf options :author)
                    :license (getf options :license (getf options :licence))
                    :tests (%tests (getf options :in-order-to)))))

(defun %define-system (name options perform)
  (let* ((base (make-pathname :name nil :type nil :version nil
                              :defaults (or *load-truename* *default-pathname-defaults*)))
         (system (%parse-component :system (%name name) options base)))
    (setf (component-asd system) (car *reading-asd*)
          (component-source-directory system) base
          (component-perform system) perform)
    (if *reading-asd*
        (push system *definitions*)
        (setf (gethash (component-name system) *systems*) system))
    system))

(defmacro defsystem (name &rest options)
  (let* ((absent (gensym)) (op (getf options :perform absent)))
    (unless (or (eq op absent)
                (and (%test-op-p (first op)) (= (length (second op)) 2) (cddr op)))
      (error "DEFSYSTEM の :perform が正しくありません: ~S" op))
    `(progn
       (%ensure-loaded)
       (%define-system ',name ',options ,(unless (eq op absent) `(lambda ,(second op) ,@(cddr op)))))))

;; .asd 全体が読めてから、そのファイルに属する定義をまとめて入れ替える。
;; 名前/tests などが取り除かれたときに前の定義を残さない。
(defun load-asd (file)
  (let* ((path (truename file)) (key (namestring path)) (date (file-write-date path)))
    (when (member key *reading-asd* :test #'string=)
      (error "ASDF の定義ファイルの読み込みが循環しています: ~A" path))
    (let ((*reading-asd* (cons key *reading-asd*)) (*definitions* nil)
          (*package* (find-package :asdf-user)))
      (load path)
      (dolist (old (cdr (gethash key *asd-files*)))
        (when (eq old (gethash (component-name old) *systems*))
          (remhash (component-name old) *systems*)))
      (dolist (system (reverse *definitions*))
        (setf (gethash (component-name system) *systems*) system))
      (setf (gethash key *asd-files*) (cons date *definitions*))
      t)))

(defun %search-asd (name)
  (let ((file (concatenate 'string (subseq name 0 (position #\/ name)) ".asd")))
    (dolist (dir *central-registry*)
      (let ((path (probe-file (merge-pathnames file (%directory dir)))))
        (when path (return-from %search-asd path))))
    (probe-file file)))

(defun find-system (designator &optional (error-p t))
  ;; 以前返したオブジェクトを渡されたときも定義ファイルの更新を調べる。
  (let* ((name (if (component-p designator) (component-name designator) (%name designator)))
         (known (gethash name *systems*))
         (path (if known (component-asd known) (%search-asd name))))
    (when path
      (let ((entry (gethash (namestring path) *asd-files*)))
        (when (or (null entry) (not (eql (car entry) (file-write-date path))))
          (load-asd path))))
    (or (gethash name *systems*)
        (when error-p (error "ASDF のシステムが見つかりません: ~A" name)))))

(defun system-source-directory (system)
  (component-source-directory (find-system system)))

(defun system-relative-pathname (system name &key type)
  (let ((path (merge-pathnames name (system-source-directory system))))
    (if type (make-pathname :type type :defaults path) path)))

;; ファイルごとに（更新日時 . 読み込んだ順番）を保存する。別の load-system が
;; 先に依存先だけを読み直した場合も、順番を比べれば読み直しの必要が分かる。
(defvar *loaded-files* (make-hash-table :test 'equal))
(defvar *sequence* 0)
(defvar *visits* nil)

(defun %load-file (path dependency)
  (let* ((key (namestring (truename path))) (date (file-write-date path))
         (previous (gethash key *loaded-files*)))
    (if (and previous (eql date (car previous)) (<= dependency (cdr previous)))
        (cdr previous)
        (progn
          (load path)
          (setf (gethash key *loaded-files*) (cons date (incf *sequence*)))
          *sequence*))))

(defun %visit (component siblings inherited)
  (let ((seen (gethash component *visits*))
        (kind (component-kind component))
        (dependency inherited))
    (when (eq seen :visiting)
      (error "ASDF の依存関係が循環しています: ~A" (component-name component)))
    (when seen (return-from %visit seen))
    (setf (gethash component *visits*) :visiting)
    (dolist (name (component-depends-on component))
      (let ((other (if (eq kind :system) (find-system name)
                       (find name siblings :key #'component-name :test #'string=))))
        (unless other (error "ASDF の依存先が見つかりません: ~A" name))
        (setq dependency (max dependency (%visit other siblings inherited)))))
    (let ((latest dependency) (children (component-children component)))
      (when (eq kind :file)
        (setq latest (%load-file (component-path component) dependency)))
      (dolist (child children)
        (setq latest (max latest (%visit child children dependency))))
      (setf (gethash component *visits*) latest))))

(defun load-system (system)
  (let ((*visits* (or *visits* (make-hash-table))))
    (%visit (find-system system) nil 0)
    t))

(defun compile-system (system)
  (load-system system))

(defvar *testing* nil)

(defun test-system (system)
  (let* ((target (find-system system)) (name (component-name target)))
    (when (member name *testing* :test #'string=)
      (error "ASDF のテストの依存関係が循環しています: ~A" name))
    (let ((*testing* (cons name *testing*)))
      (load-system target)
      (dolist (test (component-tests target)) (test-system test))
      (when (component-perform target)
        (funcall (component-perform target) 'test-op target))
      t)))
