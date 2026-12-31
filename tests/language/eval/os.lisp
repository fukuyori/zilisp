;; OS の機能。作業場所やホスト名、環境に依存する値は出力しない。
(defun show (x) (prin1 x) (terpri))
(defmacro caught (type form)
  `(handler-case (progn ,form nil) (,type () t)))

(show (list (null (zilisp:command-line-arguments))
            (string-equal (lisp-implementation-type) "zilisp")
            (plusp (length (lisp-implementation-version)))
            (every (lambda (x) (or (null x) (stringp x)))
                   (list (machine-type) (machine-version) (machine-instance)
                         (software-type) (software-version)
                         (short-site-name) (long-site-name)))
            (let ((home (user-homedir-pathname)))
              (or (null home) (and (pathnamep home) (null (pathname-name home)))))))

;; :directory は子だけに効き、argv[0] は親で指定した相対パスのまま。
(defparameter *relative-child* "zig-out/ffi/zilisp_os_child")
(defparameter *child*
  (namestring (truename #+windows (concatenate 'string *relative-child* ".exe")
                        #-windows *relative-child*)))
(assert (equal *relative-child*
               (nth-value 1 (zilisp:run-program *relative-child* '("argv0")
                              :directory "tests/" :output :string))))
#+windows
(let ((start (zilisp:current-directory)))
  (unwind-protect
       (progn
         (setf (zilisp:current-directory) "zig-out/ffi/")
         ;; カレントに実行ファイルがあっても PATH の空要素や相対要素では探さない。
         (dolist (env '((:replace) (:replace ("PATH" . ";.;..;"))))
           (assert (caught file-error
                     (zilisp:run-program "zilisp_os_child" '("args") :environment env))))
         ;; 親の作業場所を戻し、子にだけ渡した絶対パスから探す。
         (let ((dir (namestring (zilisp:current-directory))))
           (setf (zilisp:current-directory) start)
           (assert (= 7 (zilisp:run-program "zilisp_os_child" '("args")
                          :environment (list :replace (cons "PATH" dir)))))))
    (setf (zilisp:current-directory) start)))
(let ((start (zilisp:current-directory)))
  (show (list (pathnamep start) (null (pathname-name start))
              (zilisp:run-program *relative-child* '("cwd") :directory "tests/")
              (equal (namestring start) (namestring (zilisp:current-directory)))))
  (unwind-protect
       (progn
         (setf (zilisp:current-directory) "tests/")
         (assert (equal (namestring *default-pathname-defaults*) (namestring (zilisp:current-directory))))
         (show (list (not (null (probe-file "ffi/calls.c")))
                     (zilisp:run-program *child* '("cwd")
                                         :input :inherit :output :inherit :error :inherit)
                     (caught error (setf (zilisp:current-directory) "zilisp-no-such-dir/")))))
    (setf (zilisp:current-directory) start)))

(defparameter *key* "ZILISP_OS_TEST_4598")
(setf (zilisp:getenv (string-downcase *key*)) nil)
(setf (zilisp:getenv *key*) "")
(show (equal "" (zilisp:getenv *key*)))
(setf (zilisp:getenv *key*) "日本🍋")
(show (list (zilisp:getenv *key*)
            #+windows (equal "日本🍋" (zilisp:getenv (string-downcase *key*)))
            #-windows (null (zilisp:getenv (string-downcase *key*)))))
(let ((args (list "env" *key* "ZILISP_OS_EXTRA_4598")))
  (show (nth-value 1 (zilisp:run-program *child* args :output :string
                      :environment '(("ZILISP_OS_EXTRA_4598" . "追加")))))
  (show (nth-value 1 (zilisp:run-program *child* args :output :string
                      :environment '(:replace ("ZILISP_OS_EXTRA_4598" . "置換")))))
  (show (nth-value 1 (zilisp:run-program *child* (list "env" *key*) :output :string
                      :environment '(("ZILISP_OS_TEST_4598" . "上書き"))))))
(show (list (zilisp:getenv *key*) (setf (zilisp:getenv *key*) nil) (zilisp:getenv *key*)))
(dolist (key (list "" "a=b" (string (code-char 0))))
  (show (list (caught error (zilisp:getenv key))
              (caught error (setf (zilisp:getenv key) "value")))))

;; 空文字列、空白、引用符の直前と引数の末尾の \、シェルの特殊文字をそのまま渡す。
(multiple-value-bind (code out err)
    (zilisp:run-program *child* '("args" "" "a b" "c\"d" "e\\\"f" "g h\\" "日本語" "&$*")
                        :output :string :error :string)
  (show (list code (equal out "|a b|c\"d|e\\\"f|g h\\|日本語|&$*|") err)))
(show (multiple-value-list (zilisp:run-program *child* '("echo") :input "🍋" :output :string)))
(show (multiple-value-list (zilisp:run-program *child* '("merge") :output :string :error :output)))
(show (multiple-value-list (zilisp:run-program *child* '("merge"))))

;; 入力を読まない子。標準出力と標準エラーの両方を最後まで回収する。
(let ((input (make-string 1048576 :initial-element #\x)))
  (multiple-value-bind (code out err)
      (zilisp:run-program *child* '("flood") :input input :output :string :error :string)
    (show (list code (length out) (char out 0) (length err) (char err 0))))
  (show (caught zilisp:program-timeout
                (zilisp:run-program *child* '("wait") :input input :output :string
                                    :error :string :timeout 0.05))))
(show (list (caught error (zilisp:run-program *child* '("invalid") :output :string))
            (caught error (zilisp:run-program "./zilisp-no-such-program-4598" nil))
            (caught error (zilisp:run-program *child* '("args") :timeout -1))))
