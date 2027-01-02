;;;; Zilisp の標準ライブラリ（Lisp で書く部分。詳細設計 §11.2）。
;;;; 起動時に VM で読み込む（Phase 15）。ネイティブにしてから組み込む方式（§11.3 の2段階ビルド）は後の Phase で行う。
;;;; ここで定義するのは、Zig で書いた defmacro・defun の上に作る標準マクロ。
;;;; setf と一般の場所は Phase 16 から。

;;; 脱出（Phase 18）
(defmacro return (&optional value)
  `(return-from nil ,value))

;;; 条件
(defmacro when (test &body body)
  `(if ,test (progn ,@body) nil))

(defmacro unless (test &body body)
  `(if ,test nil (progn ,@body)))

;; (cond (test form...) ...)：form のない節はテストの値を返す（CLHS cond）
(defmacro cond (&rest clauses)
  (if (null clauses)
      nil
      (let ((clause (car clauses))
            (rest (cdr clauses)))
        (if (not (consp clause))
            (zl-sys::%macro-form-error "COND の節はリストでなければなりません" clause)
            (if (null (cdr clause))
                (let ((g (gensym)))
                  `(let ((,g ,(car clause)))
                     (if ,g ,g (cond ,@rest))))
                `(if ,(car clause)
                     (progn ,@(cdr clause))
                     (cond ,@rest)))))))

(defmacro and (&rest forms)
  (if (null forms)
      t
      (if (null (cdr forms))
          (car forms)
          `(if ,(car forms) (and ,@(cdr forms)) nil))))

(defmacro or (&rest forms)
  (if (null forms)
      nil
      (if (null (cdr forms))
          (car forms)
          (let ((g (gensym)))
            `(let ((,g ,(car forms)))
               (if ,g ,g (or ,@(cdr forms))))))))

;; (case key (keys form...) ... (otherwise form...))：keys はアトムかリスト。t・otherwise は最後の節だけ（CLHS case）
(defun zl-sys::%case-key-test (var keys)
  (if (listp keys)
      `(or ,@(zl-sys::%case-key-tests var keys))
      `(eql ,var ',keys)))

(defun zl-sys::%case-key-tests (var keys)
  (if (null keys)
      nil
      (cons `(eql ,var ',(car keys)) (zl-sys::%case-key-tests var (cdr keys)))))

(defun zl-sys::%case-clauses (var clauses)
  (if (null clauses)
      nil
      (let ((clause (car clauses)))
        (if (and (null (cdr clauses))
                 (or (eq (car clause) t) (eq (car clause) 'otherwise)))
            `(progn ,@(cdr clause))
            `(if ,(zl-sys::%case-key-test var (car clause))
                 (progn ,@(cdr clause))
                 ,(zl-sys::%case-clauses var (cdr clauses)))))))

(defmacro case (keyform &rest clauses)
  (let ((g (gensym)))
    `(let ((,g ,keyform))
       ,(zl-sys::%case-clauses g clauses))))

;;; 順の評価
(defmacro prog1 (first &body rest)
  (let ((g (gensym)))
    `(let ((,g ,first))
       ,@rest
       ,g)))

(defmacro prog2 (first second &body rest)
  (let ((g (gensym)))
    `(progn ,first
            (let ((,g ,second))
              ,@rest
              ,g))))

;;; ---------------------------------------------------------------------------
;;; setf と一般の場所（Phase 16。CLHS 5.1）
;;; 場所の展開は、CLHS 5.1.1.2 の5つの要素（一時変数・値の式・格納変数・格納フォーム・読み出しフォーム）を
;;; 並べたリストで表す（多値は Phase 17 なので、今はリスト。get-setf-expansion は Phase 17 で公開する）。
;;; 場所の展開関数は、シンボルの属性 zl-sys::setf-expander に置く。

(defun zl-sys::%map-gensyms (list)
  (if (null list) nil (cons (gensym) (zl-sys::%map-gensyms (cdr list)))))

(defun zl-sys::%zip (as bs)
  (if (null as) nil (cons (list (car as) (car bs)) (zl-sys::%zip (cdr as) (cdr bs)))))

;; 展開の順序：場所の展開関数（defsetf など）→ マクロの展開 → setf 関数（CLHS 5.1.2.7・5.1.2.9）
(defun zl-sys::%setf-expansion (place env)
  (cond ((symbolp place)
         (multiple-value-bind (expanded changed) (macroexpand-1 place env)
           (if changed (zl-sys::%setf-expansion expanded env)
               (let ((store (gensym)))
                 (list nil nil (list store) `(setq ,place ,store) place)))))
        ((not (consp place))
         (zl-sys::%macro-form-error "setf の場所ではありません" place))
        (t
         (let* ((head (car place))
                (macro (and (symbolp head) (macro-function head env)))
                (expander (and (symbolp head) (get head 'zl-sys::setf-expander))))
           (cond ((and expander (or (null macro) (eq macro (macro-function head))))
                  (funcall expander place env))
                 (macro
                  (zl-sys::%setf-expansion (macroexpand-1 place env) env))
                 (t
                  (let ((temps (zl-sys::%map-gensyms (cdr place)))
                        (store (gensym)))
                    (list temps (cdr place) (list store)
                          `(funcall #'(setf ,head) ,store ,@temps)
                          `(,head ,@temps)))))))))


;; 場所の一時変数を束縛し、value の値で格納の変数を束縛して body を評価するフォーム。格納の変数がちょうど 1 個でなければ
;; （(values) は 0 個、(values a b) は 2 個）value の多値で束縛する（足りない値は NIL。CLHS 5.1.2.3。Codex のレビュー P25 5回目 #1・#2）
(defun zl-sys::%bind-stores (temps vals stores value body)
  (if (and stores (null (cdr stores)))
      `(let* (,@(zl-sys::%zip temps vals) (,(car stores) ,value)) ,@body)
      `(let* ,(zl-sys::%zip temps vals)
         (multiple-value-bind ,stores ,value ,@body))))

(defun zl-sys::%expand-setf (place value env)
  (when (symbolp place) (setq place (macroexpand place env)))
  (if (symbolp place)
      `(setq ,place ,value)
      (destructuring-bind (temps vals stores store-form access) (zl-sys::%setf-expansion place env)
        (declare (ignore access))
        (zl-sys::%bind-stores temps vals stores value (list store-form)))))

(defmacro setf (&environment env &rest pairs)
  (cond ((null pairs) nil)
        ((null (cdr pairs))
         (zl-sys::%macro-form-error "SETF の引数は場所と値の組です" pairs))
        ((null (cddr pairs))
         (zl-sys::%expand-setf (car pairs) (cadr pairs) env))
        (t
         `(progn ,(zl-sys::%expand-setf (car pairs) (cadr pairs) env)
                 (setf ,@(cddr pairs))))))

(defun zl-sys::%without-environment (ll)
  (cond ((atom ll) ll)
        ((eq (car ll) '&environment) (cddr ll))
        (t (cons (car ll) (zl-sys::%without-environment (cdr ll))))))

;; (defsetf 読み出し 更新関数)：(更新関数 引数... 値) を呼ぶ。更新関数は値を返すこと（CLHS defsetf）
;; (defsetf 読み出し ラムダリスト (格納変数...) 本体...)：本体が格納フォームを作る
(defmacro defsetf (access &rest rest)
  (if (and rest (car rest) (symbolp (car rest)))
      (let ((update (car rest)))
        `(eval-when (:compile-toplevel :load-toplevel :execute)
           (zl-sys::%put ',access 'zl-sys::setf-expander
                         (lambda (place env)
                           (declare (ignore env))
                           (let ((temps (zl-sys::%map-gensyms (cdr place)))
                                 (store (gensym)))
                             (list temps (cdr place) (list store)
                                   (cons ',update (append temps (list store)))
                                   (cons ',access temps)))))
           ,@(if (fboundp 'zl-sys::%save-doc)
                 `((zl-sys::%save-doc ',access 'setf ,(cadr rest))) nil)
           ',access))
      (destructuring-bind (lambda-list store-vars &body body) rest
        (let ((env (cadr (member '&environment lambda-list))) (raw (gensym)))
          `(eval-when (:compile-toplevel :load-toplevel :execute)
             (zl-sys::%put ',access 'zl-sys::setf-expander
                           (lambda (place ,raw)
                             (let* ((temps (zl-sys::%map-gensyms (cdr place)))
                                    (stores (zl-sys::%map-gensyms ',store-vars))
                                    (store-form
                                      (destructuring-bind ,store-vars stores
                                        (destructuring-bind ,(if env (cons env (zl-sys::%without-environment lambda-list)) lambda-list)
                                            ,(if env `(cons ,raw temps) 'temps)
                                          ,@body))))
                               (list temps (cdr place) stores store-form (cons ',access temps)))))
             ,@(if (fboundp 'zl-sys::%save-doc)
                   `((zl-sys::%save-doc ',access 'setf ,(and (cdr body) (stringp (car body)) (car body)))) nil)
             ',access)))))

;; 標準の場所
(defsetf car zl-sys::%set-car)
(defsetf cdr zl-sys::%set-cdr)
(defsetf first zl-sys::%set-car)
(defsetf rest zl-sys::%set-cdr)
(defsetf caar (x) (v) `(zl-sys::%set-car (car ,x) ,v))
(defsetf cadr (x) (v) `(zl-sys::%set-car (cdr ,x) ,v))
(defsetf cdar (x) (v) `(zl-sys::%set-cdr (car ,x) ,v))
(defsetf cddr (x) (v) `(zl-sys::%set-cdr (cdr ,x) ,v))
(defsetf caddr (x) (v) `(zl-sys::%set-car (cddr ,x) ,v))
(defsetf cdddr (x) (v) `(zl-sys::%set-cdr (cddr ,x) ,v))
(defsetf cadddr (x) (v) `(zl-sys::%set-car (cdddr ,x) ,v))
(defsetf second (x) (v) `(zl-sys::%set-car (cdr ,x) ,v))
(defsetf third (x) (v) `(zl-sys::%set-car (nthcdr 2 ,x) ,v))
(defsetf fourth (x) (v) `(zl-sys::%set-car (nthcdr 3 ,x) ,v))
(defsetf fifth (x) (v) `(zl-sys::%set-car (nthcdr 4 ,x) ,v))
(defsetf sixth (x) (v) `(zl-sys::%set-car (nthcdr 5 ,x) ,v))
(defsetf seventh (x) (v) `(zl-sys::%set-car (nthcdr 6 ,x) ,v))
(defsetf eighth (x) (v) `(zl-sys::%set-car (nthcdr 7 ,x) ,v))
(defsetf ninth (x) (v) `(zl-sys::%set-car (nthcdr 8 ,x) ,v))
(defsetf tenth (x) (v) `(zl-sys::%set-car (nthcdr 9 ,x) ,v))
(defsetf nth (n l) (v) `(zl-sys::%set-car (nthcdr ,n ,l) ,v))
(defsetf aref zl-sys::%aset)
(defsetf svref zl-sys::%svset)
(defsetf char zl-sys::%set-char)
(defsetf schar zl-sys::%set-char)
(defsetf row-major-aref zl-sys::%set-row-major-aref)
(defsetf fill-pointer zl-sys::%set-fill-pointer)
(defsetf gethash zl-sys::%puthash)
(defsetf get zl-sys::%put)
(defsetf symbol-value set)
(defsetf symbol-function zl-sys::%set-fdefinition)
(defsetf fdefinition zl-sys::%set-fdefinition)

;; (setf (getf 場所 指示子 [既定値]) 値)：場所の属性リストを書き換える（場所そのものにも新しいリストを書く）
(zl-sys::%put 'getf 'zl-sys::setf-expander
              (lambda (form env)
                (destructuring-bind (plist-place indicator &optional default) (cdr form)
                  (destructuring-bind (temps vals stores store-form access) (zl-sys::%setf-expansion plist-place env)
                    (let ((itemp (gensym))
                          (dtemp (gensym))
                          (store (gensym)))
                      (list (append temps (list itemp dtemp))
                            (append vals (list indicator default))
                            (list store)
                            ;; Codex のレビュー P25 6回目 #1：内側の格納の変数をすべて束縛し、足りない値は NIL にする
                            (zl-sys::%bind-stores nil nil stores `(zl-sys::%putf ,access ,itemp ,store)
                                                  (list store-form store))
                            `(getf ,access ,itemp ,dtemp)))))))

;; 場所を更新するマクロ（CLHS 5.1.2：場所の部分のフォームは1回だけ、左から順に評価する）
;; incf・decf の展開。増やす量は場所の部分の後、場所の値を読む前に評価する（増やす量が場所を書き換えても、書き換えた後の
;; 値に足す。SBCL 2.6.7 と同じ。Codex のレビュー P25 7回目 #1）。増やす量が数なら一時変数を使わない
(defun zl-sys::%expand-incf (op place delta env)
  (let ((d (if (numberp delta) delta (gensym "DELTA"))))
    (when (symbolp place) (setq place (macroexpand place env)))
    (if (symbolp place)
        (if (numberp delta)
            `(setq ,place (,op ,place ,d))
            `(let ((,d ,delta)) (setq ,place (,op ,place ,d))))
        (destructuring-bind (temps vals stores store-form access) (zl-sys::%setf-expansion place env)
          (if (numberp delta)
              (zl-sys::%bind-stores temps vals stores `(,op ,access ,d) (list store-form))
              (zl-sys::%bind-stores (append temps (list d)) (append vals (list delta)) stores `(,op ,access ,d)
                                    (list store-form)))))))

(defmacro incf (&environment env place &optional (delta 1))
  (zl-sys::%expand-incf '+ place delta env))

(defmacro decf (&environment env place &optional (delta 1))
  (zl-sys::%expand-incf '- place delta env))

;; push：item は場所の部分より先に評価する（CLHS push）
(defmacro push (&environment env item place)
  (when (symbolp place) (setq place (macroexpand place env)))
  (if (symbolp place)
      `(setq ,place (cons ,item ,place))
      (let ((g (gensym)))
        (destructuring-bind (temps vals stores store-form access) (zl-sys::%setf-expansion place env)
          (zl-sys::%bind-stores (cons g temps) (cons item vals) stores `(cons ,g ,access) (list store-form))))))

(defmacro pop (&environment env place)
  (let ((g (gensym)))
    (when (symbolp place) (setq place (macroexpand place env)))
    (if (symbolp place)
        `(let ((,g ,place))
           (setq ,place (cdr ,g))
           (car ,g))
        (destructuring-bind (temps vals stores store-form access) (zl-sys::%setf-expansion place env)
          (zl-sys::%bind-stores (append temps (list g)) (append vals (list access)) stores `(cdr ,g)
                                (list store-form `(car ,g)))))))

;;; ---------------------------------------------------------------------------
;;; 多値（Phase 17。CLHS 5.3）

(defmacro nth-value (n form)
  `(nth ,n (multiple-value-list ,form)))

;; (multiple-value-setq (変数...) フォーム)：変数に値を順に代入し、主値を返す
(defmacro multiple-value-setq (vars form)
  ;; シンボルマクロの場所の部分フォームは右辺より先に評価する。
  (if vars `(values (setf (values ,@vars) ,form)) `(values ,form)))

;; get-setf-expansion：場所の展開の5つの値（Phase 16 の zl-sys::%setf-expansion のリストを多値にする）
(defun get-setf-expansion (place &optional env)
  (values-list (zl-sys::%setf-expansion place env)))

;; (define-setf-expander 読み出し ラムダリスト 本体...)：本体が5つの値を返す（CLHS define-setf-expander）
(defmacro define-setf-expander (access lambda-list &body body)
  (let ((place (gensym)) (env (or (cadr (member '&environment lambda-list)) (gensym))))
    `(eval-when (:compile-toplevel :load-toplevel :execute)
       (zl-sys::%put ',access 'zl-sys::setf-expander
                     (lambda (,place ,env)
                       (multiple-value-list
                        (destructuring-bind ,(zl-sys::%without-environment lambda-list) (cdr ,place) ,@body))))
       ',access)))

;;; 反復（Phase 19）：psetq・dolist・dotimes・do・do*、mapcar・mapc・mapcan・nconc・reduce、loop

;; 本体の先頭の宣言と、残りのフォーム
(defun zl-sys::%body-declarations (body)
  (if (and (consp body) (consp (car body)) (eq (car (car body)) 'declare))
      (cons (car body) (zl-sys::%body-declarations (cdr body)))
      nil))

(defun zl-sys::%body-forms (body)
  (if (and (consp body) (consp (car body)) (eq (car (car body)) 'declare))
      (zl-sys::%body-forms (cdr body))
      body))

;; (psetq 変数 値 ...)：値をすべて求めてから代入する（CLHS psetq）
(defmacro psetq (&rest pairs)
  (let ((temps nil) (sets nil) (p pairs))
    (tagbody
     next
       (if (null p) (go done))
       (if (null (cdr p)) (zl-sys::%macro-simple-error "PSETQ の引数は変数と値の組です" pairs))
       (let ((g (gensym)))
         (setq temps (cons (list g (car (cdr p))) temps))
         (setq sets (cons (car p) (cons g sets))))
       (setq p (cdr (cdr p)))
       (go next)
     done)
    `(let ,(reverse temps) (setq ,@sets) nil)))

;; (dolist (変数 リスト [結果]) 本体...)：本体は暗黙の tagbody。結果は変数を NIL に束縛して評価する（CLHS dolist）
(defmacro dolist ((var list-form &optional result) &body body)
  (let ((l (gensym "LIST")) (top (gensym "TOP")) (end (gensym "END")))
    `(block nil
       (let ((,l ,list-form))
         (tagbody
          ,top
            (if (endp ,l) (go ,end))
            (let ((,var (car ,l)))
              ,@(zl-sys::%body-declarations body)
              (tagbody ,@(zl-sys::%body-forms body)))
            (setq ,l (cdr ,l))
            (go ,top)
          ,end))
       ;; 結果の式の束縛にも、本体の宣言を付ける（special 宣言などが結果の式にも効くように。Codex のレビュー P19 #8）
       (let ((,var nil))
         (declare (ignorable ,var))
         ,@(zl-sys::%body-declarations body)
         ,result))))

;; (dotimes (変数 回数 [結果]) 本体...)：結果は変数が回数のときに評価する（CLHS dotimes）
(defmacro dotimes ((var count-form &optional result) &body body)
  (let ((n (gensym "COUNT")) (top (gensym "TOP")) (end (gensym "END")))
    `(block nil
       (let ((,n ,count-form) (,var 0))
         ,@(zl-sys::%body-declarations body)
         (tagbody
          ,top
            (if (>= ,var ,n) (go ,end))
            (tagbody ,@(zl-sys::%body-forms body))
            (setq ,var (1+ ,var))
            (go ,top)
          ,end)
         ,result))))

;; do・do* の展開（do は並列に、do* は順に束縛・更新する）
(defun zl-sys::%do-expansion (specs end-clause body let-op set-op)
  (let ((bindings nil) (steps nil) (top (gensym "TOP")) (end (gensym "END")))
    (if (not (consp end-clause))
        (zl-sys::%macro-simple-error "DO の終了の節はリストでなければなりません" end-clause))
    (dolist (s specs)
      (cond ((symbolp s) (setq bindings (cons s bindings)))
            ;; (変数 [初期値 [更新]])：変数はシンボル、長さ 1〜3 の真のリスト（SBCL と同じくそれ以外はエラー）
            ((and (consp s)
                  (or (not (symbolp (car s)))
                      (not (listp (cdr s)))
                      (and (cdr s) (not (listp (cdr (cdr s)))))
                      (and (cdr s) (cdr (cdr s)) (cdr (cdr (cdr s))))))
             (zl-sys::%macro-simple-error "DO の変数の指定が正しくありません" s))
            ((consp s)
             (setq bindings (cons (if (cdr s) (list (car s) (car (cdr s))) (list (car s))) bindings))
             (if (cdr (cdr s))
                 (setq steps (cons (car (cdr (cdr s))) (cons (car s) steps)))))
            (t (zl-sys::%macro-simple-error "DO の変数の指定が正しくありません" s))))
    `(block nil
       (,let-op ,(reverse bindings)
         ,@(zl-sys::%body-declarations body)
         (tagbody
          ,top
            (if ,(car end-clause) (go ,end))
            (tagbody ,@(zl-sys::%body-forms body))
            ,@(if steps (list (cons set-op (reverse steps))))
            (go ,top)
          ,end)
         ,@(if (cdr end-clause) (cdr end-clause) (list nil))))))

(defmacro do (specs end-clause &body body)
  (zl-sys::%do-expansion specs end-clause body 'let 'psetq))

(defmacro do* (specs end-clause &body body)
  (zl-sys::%do-expansion specs end-clause body 'let* 'setq))

;;; 写像と畳み込み（Phase 19。列の関数の全体は Phase 21）

(defun zl-sys::%cars (lists)
  (if lists (cons (car (car lists)) (zl-sys::%cars (cdr lists))) nil))

(defun zl-sys::%cdrs (lists)
  (if lists (cons (cdr (car lists)) (zl-sys::%cdrs (cdr lists))) nil))

(defun zl-sys::%any-endp (lists)
  (if lists (if (endp (car lists)) t (zl-sys::%any-endp (cdr lists))) nil))

(defun mapcar (function list &rest more-lists)
  (let ((head nil) (tail nil))
    (if (null more-lists)
        (dolist (x list)
          (let ((c (cons (funcall function x) nil)))
            (if tail (rplacd tail c) (setq head c))
            (setq tail c)))
        (do ((lists (cons list more-lists) (zl-sys::%cdrs lists)))
            ((zl-sys::%any-endp lists))
          (let ((c (cons (apply function (zl-sys::%cars lists)) nil)))
            (if tail (rplacd tail c) (setq head c))
            (setq tail c))))
    head))

(defun mapc (function list &rest more-lists)
  (if (null more-lists)
      (dolist (x list) (funcall function x))
      (do ((lists (cons list more-lists) (zl-sys::%cdrs lists)))
          ((zl-sys::%any-endp lists))
        (apply function (zl-sys::%cars lists))))
  list)

(defun nconc (&rest lists)
  (let ((result nil) (tail nil))
    (do ((ls lists (cdr ls)))
        ((null ls) result)
      (let ((l (car ls)))
        (cond ((null (cdr ls)) (if tail (rplacd tail l) (setq result l)))
              ((null l))
              (t (if tail (rplacd tail l) (setq result l))
                 (setq tail (last l))))))))

;; 結果のリストを nconc でつなぐ（apply を使うと、要素の数が call-arguments-limit を超えられない。agy のレビュー 0.3 #6）
(defun mapcan (function list &rest more-lists)
  (let ((head nil) (tail nil))
    (do ((rs (apply #'mapcar function list more-lists) (cdr rs)))
        ((null rs) head)
      (let ((l (car rs)))
        (cond ((null (cdr rs)) (if tail (rplacd tail l) (setq head l)))
              ((null l))
              (t (if tail (rplacd tail l) (setq head l))
                 (setq tail (last l))))))))

;; (setf (values 場所 …) 値)：各場所に多値の各値を入れ、入れた値を多値で返す（CLHS 5.1.2.3。Codex のレビュー P25 4回目 #5）。
;; 場所の格納の変数の2つ目以降は NIL にする。dolist・mapcar を使うので、それらの定義の後ろに置く
(define-setf-expander values (&environment env &rest places)
  (let ((temps nil) (vals nil) (stores nil) (sets nil) (gets nil) (results nil))
    (dolist (p places)
      (destructuring-bind (ts vs ss sf af) (zl-sys::%setf-expansion p env)
        (setq temps (append temps ts)
              vals (append vals vs)
              ;; Codex のレビュー P25 6回目 #2：格納の変数がなければ値を消費せず、その位置には NIL を返す
              stores (append stores (if ss (list (car ss)) nil))
              results (append results (list (car ss)))
              sets (append sets (list (if (cdr ss)
                                          `(let ,(mapcar (lambda (s) (list s nil)) (cdr ss)) ,sf)
                                          sf)))
              gets (append gets (list af)))))
    (values temps vals stores `(progn ,@sets (values ,@results)) `(values ,@gets))))

;; 部分フォームをすべて左から評価し、各場所の格納変数を次の場所の値で束縛してから書き戻す。
;; shiftf の返す値の数も、最初の場所の格納変数の数に合わせる（gethash なら 1 個）。
(defun zl-sys::%expand-shift (places shiftp new-value env)
  (let* ((exps (mapcar (lambda (place) (zl-sys::%setf-expansion place env)) places))
         (bindings (mapcan (lambda (e) (zl-sys::%zip (first e) (second e))) exps))
         (first-read (fifth (car exps)))
         (outputs (if shiftp (zl-sys::%map-gensyms (third (car exps)))))
         (body (append (mapcar #'fourth exps) (list (if shiftp `(values ,@outputs)))))
         (source (if shiftp new-value first-read)))
    (dolist (e (reverse exps))
      (setq body (list (zl-sys::%bind-stores nil nil (third e) source body))
            source (fifth e)))
    `(let* ,bindings
       ,(if shiftp (zl-sys::%bind-stores nil nil outputs first-read body) (car body)))))

(defmacro rotatef (&environment env &rest places)
  (if places (zl-sys::%expand-shift places nil nil env)))

(defmacro shiftf (&environment env &rest args)
  (if (null (cdr args))
      (zl-sys::%macro-simple-error "SHIFTF には場所と新しい値が必要です" args)
      (zl-sys::%expand-shift (butlast args) t (car (last args)) env)))

;; 列の start〜end の要素のリスト。範囲と型は subseq が確かめる（SBCL と同じ type-error。agy のレビュー 0.3 #2）
(defun zl-sys::%sequence-list (seq start end)
  (let ((s (subseq seq start end)))
    (if (listp s) s (coerce s 'list))))

(defun reduce (function sequence &key key from-end (start 0) end (initial-value nil initial-value-p))
  (let ((items (zl-sys::%sequence-list sequence start end)))
    ;; :from-end では、:key も後ろの要素から順に呼ぶ（SBCL 2.6.7 と同じ。Codex のレビュー P19 #9）
    (if from-end (setq items (reverse items)))
    (if key (setq items (mapcar key items)))
    (if (null items)
        ;; 要素がなければ関数を引数なしで呼ぶ。値は主値だけ（SBCL 2.6.7 と同じ。Codex のレビュー P25 14回目の調査）
        (if initial-value-p initial-value (values (funcall function)))
        (let ((acc (if initial-value-p initial-value (car items))))
          (dolist (x (if initial-value-p items (cdr items)) acc)
            (setq acc (if from-end (funcall function x acc) (funcall function acc x))))))))

;;; loop（Phase 19。独自の実装。CLHS 6.1）
;;; 対応する句：named、with、for・as（from・upfrom・downfrom・to・upto・below・downto・above・by、in・on（by）、
;;; = … then、across、being the hash-keys・hash-values（using））、repeat、initially・finally、do・doing、
;;; collect・append・nconc・sum・count・maximize・minimize（into）、while・until、always・never・thereis、return、
;;; when・if・unless（and・else・end・it）、loop-finish。分解（(a b)、(a . b)、nil で読み飛ばす）。
;;; for・with の and による並列の束縛。未対応の句（being の elements・symbols など）は明示的なエラーにする。
;;; 展開：(block 名前 (let* (束縛...) (tagbody 前処理 最初の検査 本体のタグ 本体 更新と検査 (go 本体のタグ) 終わりのタグ 後処理 (return-from 名前 既定の値))))

(defun zl-sys::%loop-keyword-p (x names)
  (if (and x (symbolp x))
      (let ((n (symbol-name x)) (found nil))
        (dolist (k names found) (if (string= n k) (setq found t))))
      nil))

(defmacro loop-finish ()
  '(go zl-sys::%loop-end))

(defmacro loop (&rest forms)
  (if (and forms (consp (car forms)))
      ;; 単純な loop：(loop 複合フォーム...)
      (let ((top (gensym "TOP")))
        `(block nil (tagbody ,top ,@forms (go ,top))))
      (zl-sys::%loop-expand forms)))

(defun zl-sys::%loop-expand (forms)
  (let ((rest forms)
        (name nil)
        (bindings nil)
        (prologue nil)
        (epilogue nil)
        (first-code nil)
        (step-code nil)
        (parallel nil)
        (group-vars nil)
        (group-before nil)
        (group-first nil)
        (group-step nil)
        (group-after nil)
        (group-advance nil)
        (body nil)
        (result-var nil)
        (default-return nil)
        (bound-accumulators nil)
        (it-var nil)
        (body-tag (gensym "BODY")))
    (labels ((peek () (car rest))
             (next () (let ((x (car rest))) (setq rest (cdr rest)) x))
             (at (&rest names) (zl-sys::%loop-keyword-p (car rest) names))
             (need-form (what)
               (if (null rest) (zl-sys::%macro-form-error "LOOP の句の後ろにフォームがありません" what))
               (next))
             (bind (var init) (setq bindings (cons (list var init) bindings)))
             (bind-pattern (pat)
               (cond ((null pat))
                     ((symbolp pat) (bind pat nil))
                     ((consp pat) (bind-pattern (car pat)) (bind-pattern (cdr pat)))
                     (t (zl-sys::%macro-form-error "LOOP の変数が正しくありません" pat))))
             ;; 初期値のない with：パターンの変数ごとに、型（パターンと同じ形の型のリストか、全体に1つの型）の既定値
             (bind-defaults (pat type)
               (cond ((null pat))
                     ((symbolp pat) (bind pat (type-default type)))
                     ((consp pat)
                      (bind-defaults (car pat) (if (consp type) (car type) type))
                      (bind-defaults (cdr pat) (if (consp type) (cdr type) type)))
                     (t (zl-sys::%macro-form-error "LOOP の変数が正しくありません" pat))))
             ;; 分解して束縛する（with。パターンの変数を、初期値の一時変数の car・cdr で束縛する）
             (bind-destructuring (pat init)
               (cond ((null pat) (bind (gensym "IGNORE") init))
                     ((symbolp pat) (bind pat init))
                     ((consp pat)
                      (let ((g (gensym "WITH")))
                        (bind g init)
                        (labels ((walk (p e)
                                   (cond ((null p))
                                         ((symbolp p) (bind p e))
                                         ((consp p) (walk (car p) `(car ,e)) (walk (cdr p) `(cdr ,e)))
                                         (t (zl-sys::%macro-form-error "LOOP の変数が正しくありません" p)))))
                          (walk pat g))))
                     (t (zl-sys::%macro-form-error "LOOP の変数が正しくありません" pat))))
             (destructure (pat expr)
               (cond ((null pat) nil)
                     ((symbolp pat) (list (list 'setq pat expr)))
                     (t (append (destructure (car pat) (list 'car expr))
                                (destructure (cdr pat) (list 'cdr expr))))))
             (assign (pat form)
               (if (symbolp pat)
                   (if pat (list (list 'setq pat form)) nil)
                   (let ((g (gensym)))
                     (list `(let ((,g ,form)) ,@(destructure pat g))))))
             ;; 型の指定を読み飛ばし、型（なければ NIL）を返す
             (skip-type (&optional pat)
               (cond ((at "OF-TYPE") (next) (need-form "OF-TYPE"))
                     ((and (consp pat) (consp (peek))) (next))
                     ((at "FIXNUM" "FLOAT" "INTEGER" "NUMBER" "REAL" "SINGLE-FLOAT" "DOUBLE-FLOAT"
                          "SHORT-FLOAT" "LONG-FLOAT" "RATIONAL" "BIT" "SYMBOL" "LIST" "STRING" "CHARACTER") (next))
                     (t nil)))
             ;; with の変数の、型による既定の初期値（数の型なら 0。CLHS 6.1.2.2。Codex のレビュー P19 #10）
             (type-default (type)
               (if (consp type) (setq type (car type)))
               (cond ((zl-sys::%loop-keyword-p type '("FIXNUM" "INTEGER" "NUMBER" "REAL" "RATIONAL" "BIT"
                                                      "SIGNED-BYTE" "UNSIGNED-BYTE" "MOD")) 0)
                     ((zl-sys::%loop-keyword-p type '("FLOAT" "SINGLE-FLOAT" "SHORT-FLOAT")) 0.0)
                     ((zl-sys::%loop-keyword-p type '("DOUBLE-FLOAT" "LONG-FLOAT")) 0.0d0)
                     (t nil)))
             (add-first (forms) (setq first-code (append (reverse forms) first-code)))
             (add-step (forms) (setq step-code (append (reverse forms) step-code)))
             ;; 初期式・更新式は左から順に一度ずつ評価する。分解も全式の評価後に行う。
             (parallel-sets (pairs)
               (let ((temps nil) (sets nil))
                 (dolist (pair pairs)
                   (let ((g (gensym "NEXT")))
                     (push (list g (cdr pair)) temps)
                     (setq sets (append sets (destructure (car pair) g)))))
                 (if pairs (list `(let ,temps ,@sets)))))
             ;; 変数を束縛する前に、組全体のリスト・ベクトル・開始値などを評価する。
             (group-p ()
               (or parallel (at "AND")))
             (check-group-vars (group)
               (let ((seen nil))
                 (labels ((walk (pat)
                            (cond ((consp pat) (walk (car pat)) (walk (cdr pat)))
                                  ((null pat))
                                  ((or (not (symbolp pat)) (member pat seen))
                                   (zl-sys::%macro-form-error "LOOP の変数が正しくないか重複しています" pat))
                                  (t (push pat seen)))))
                   (dolist (entry group) (walk (car entry))))))
             (group-element (var type test value advance)
               (push (list var type) group-vars)
               (push test group-before)
               (push (cons var value) group-first)
               (push (cons var value) group-step)
               (push advance group-advance))
             (parse-for ()
               (tagbody
                more
                  (parse-for-item)
                  (if (at "AND") (progn (next) (setq parallel t) (go more))))
               (when parallel
                 (check-group-vars group-vars)
                 (dolist (entry (reverse group-vars))
                   (if (cddr entry)
                       (bind (car entry) (caddr entry))
                       (bind-defaults (car entry) (cadr entry))))
                 ;; SBCL と同じく in・across・分解する on は代入の前に検査し、
                 ;; 数列・単一変数の on・ハッシュ表は代入後に検査する。
                 (let ((before (reverse group-before))
                       (after (append (reverse group-after) (reverse group-advance))))
                   (add-first (append before (parallel-sets group-first) after))
                   (add-step (append before (parallel-sets group-step) after)))
                 (setq parallel nil group-vars nil group-before nil group-first nil
                       group-step nil group-after nil group-advance nil)))
             ;; for・as の句
             (parse-for-item ()
               (let* ((var (need-form "FOR")) (type (skip-type var)))
                 (cond
                   ((at "IN" "ON")
                    (let ((on (at "ON")) (tail (gensym "TAIL")) (by nil))
                      (next)
                      (bind tail (need-form (if on "ON" "IN")))
                      ;; by の関数は初めに一度だけ評価する（SBCL と同じ。Codex のレビュー 0.3 #9）
                      (if (at "BY") (let ((f (gensym "BY"))) (next) (bind f (need-form "BY")) (setq by f)))
                      (let* ((direct (and on var (symbolp var) (group-p)))
                             (cursor (if direct var tail))
                             (test `(if (,(if on 'atom 'endp) ,cursor) (go zl-sys::%loop-end)))
                             (value (if on tail `(car ,tail)))
                             (step (if by `(funcall ,by ,cursor) `(cdr ,cursor)))
                             (advance `(setq ,tail ,step)))
                        (cond (direct
                               (push (list var type tail) group-vars)
                               (push (cons var step) group-step)
                               (push test group-after))
                              ((group-p) (group-element var type test value advance))
                              (t (bind-pattern var)
                                 (add-first (cons test (assign var value)))
                                 (add-step (cons advance (cons test (assign var value)))))))))
                   ((at "=")
                    (next)
                    (let ((init (need-form "=")) (then nil) (has-then nil))
                      (if (at "THEN") (progn (next) (setq then (need-form "THEN")) (setq has-then t)))
                      (unless has-then (setq then init))
                      (if (group-p)
                          (progn (push (list var type) group-vars)
                                 (push (cons var init) group-first)
                                 (push (cons var then) group-step))
                          (progn (bind-pattern var)
                                 (add-first (assign var init))
                                 (add-step (assign var then))))))
                   ((at "ACROSS")
                    (next)
                    (let ((vec (gensym "VECTOR")) (i (gensym "INDEX")))
                      (bind vec (need-form "ACROSS"))
                      (bind i 0)
                      (let ((limit `(length ,vec)) (value `(aref ,vec ,i)) (advance `(setq ,i (1+ ,i))))
                        (when (group-p)
                          (setq limit (gensym "LIMIT"))
                          (bind limit `(length ,vec)))
                        (let ((test `(if (>= ,i ,limit) (go zl-sys::%loop-end))))
                          (if (group-p)
                              (group-element var type test value advance)
                              (progn (bind-pattern var)
                                     (add-first (cons test (assign var value)))
                                     (add-step (cons advance (cons test (assign var value))))))))))
                   ((at "BEING")
                    (next)
                    (if (at "EACH" "THE") (next))
                    (let ((kind (next)) (pairs (gensym "PAIRS")) (other nil) (keys nil))
                      (cond ((zl-sys::%loop-keyword-p kind '("HASH-KEY" "HASH-KEYS")) (setq keys t))
                            ((zl-sys::%loop-keyword-p kind '("HASH-VALUE" "HASH-VALUES")) (setq keys nil))
                            ;; CLHS 6.1.2.1.7 の symbol の種類と SBCL 2.6.7 の拡張の elements は未実装。それ以外の名前は形の誤り
                            ;; （Codex のレビュー P25 5回目 #6）
                            ((zl-sys::%loop-keyword-p kind '("SYMBOL" "SYMBOLS" "PRESENT-SYMBOL" "PRESENT-SYMBOLS"
                                                              "EXTERNAL-SYMBOL" "EXTERNAL-SYMBOLS" "ELEMENT" "ELEMENTS"))
                             (zl-sys::%unimplemented-error "LOOP の being のこの種類は未実装です" kind))
                            (t (zl-sys::%macro-form-error "LOOP の being の種類が正しくありません" kind)))
                      (if (at "OF" "IN") (next) (zl-sys::%macro-form-error "LOOP の being には of が必要です" (peek)))
                      (bind pairs `(zl-sys::%hash-pairs ,(need-form "OF")))
                      (if (at "USING")
                          (progn
                            (next)
                            (let ((u (next)))
                              ;; hash-keys には (hash-value 変数)、hash-values には (hash-key 変数)（SBCL と同じ）
                              (if (not (and (consp u) (consp (cdr u)) (null (cdr (cdr u)))
                                            (zl-sys::%loop-keyword-p (car u) (if keys '("HASH-VALUE" "HASH-VALUES") '("HASH-KEY" "HASH-KEYS")))))
                                  (zl-sys::%macro-form-error "LOOP の using の形が正しくありません" u))
                              (setq other (car (cdr u))))))
                      (let ((sets (append (assign var (if keys `(car (car ,pairs)) `(cdr (car ,pairs))))
                                          (if other (assign other (if keys `(cdr (car ,pairs)) `(car (car ,pairs))))))))
                        (if (group-p)
                            (progn
                              (push (list var type) group-vars)
                              (if other (push (list other nil) group-vars))
                              ;; 表を読み切ったとき、キーと値には NIL が残る。
                              (push `(progn ,@sets
                                            (if (endp ,pairs) (go zl-sys::%loop-end))
                                            (setq ,pairs (cdr ,pairs))) group-after))
                            (progn
                              (bind-pattern var)
                              (if other (bind-pattern other))
                              (add-first (cons `(if (endp ,pairs) (go zl-sys::%loop-end)) sets))
                              (add-step (cons `(setq ,pairs (cdr ,pairs))
                                              (cons `(if (endp ,pairs) (go zl-sys::%loop-end)) sets))))))))
                   ((at "FROM" "UPFROM" "DOWNFROM" "TO" "UPTO" "BELOW" "DOWNTO" "ABOVE" "BY")
                    (parse-arithmetic var))
                   (t (zl-sys::%macro-form-error "LOOP の for の形が正しくありません" (peek))))))
             ;; 部分節は書いた順に評価する（CLHS 6.1.2.1.1）。上り・下りの向きが矛盾すればエラー、by は正の数（SBCL と同じ。
             ;; agy のレビュー 0.3 #4）
             (parse-arithmetic (var)
               (let ((has-start nil) (has-limit nil) (has-by nil) (inclusive t) (start-dir nil) (limit-dir nil)
                     (start (gensym "START")) (lim (gensym "LIMIT")) (stp (gensym "STEP")) (down nil) (test nil))
                 (if (not (and var (symbolp var)))
                     (zl-sys::%macro-form-error "LOOP の for の数の変数はシンボルでなければなりません" var))
                 (tagbody
                  next
                    (cond ((at "FROM" "UPFROM" "DOWNFROM")
                           (if has-start (zl-sys::%macro-form-error "LOOP の for の開始の値が2つあります" (peek)))
                           (setq start-dir (cond ((at "UPFROM") :up) ((at "DOWNFROM") :down) (t nil)))
                           (next) (setq has-start t) (bind start (need-form "FROM")))
                          ((at "TO" "UPTO" "BELOW" "DOWNTO" "ABOVE")
                           (if has-limit (zl-sys::%macro-form-error "LOOP の for の終わりの値が2つあります" (peek)))
                           (setq limit-dir (cond ((at "UPTO" "BELOW") :up) ((at "DOWNTO" "ABOVE") :down) (t nil)))
                           (setq inclusive (not (at "BELOW" "ABOVE")))
                           (next) (setq has-limit t) (bind lim (need-form "TO")))
                          ((at "BY")
                           (if has-by (zl-sys::%macro-form-error "LOOP の for の by が2つあります" (peek)))
                           (next) (setq has-by t) (bind stp (need-form "BY")))
                          (t (go done)))
                    (go next)
                  done)
                 (if (and start-dir limit-dir (not (eq start-dir limit-dir)))
                     (zl-sys::%macro-form-error "LOOP の for の上り・下りの向きが矛盾しています" var))
                 (setq down (or (eq start-dir :down) (eq limit-dir :down)))
                 ;; ループの変数は、部分節の式をすべて評価した後で束縛する（to・by の式は外側の同じ名前の変数を見る。
                 ;; SBCL と同じ。Codex のレビュー 0.3 修正の修正 #1）
                 (if (group-p)
                     (push (list var nil (if has-start start 0)) group-vars)
                     (bind var (if has-start start 0)))
                 (if has-by
                     (add-first (list `(if (not (plusp ,stp)) (zl-sys::%type-error ,stp '(and real (satisfies plusp))))))
                     (bind stp 1))
                 (progn
                   (if has-limit
                       (setq test `(if ,(if down
                                            (if inclusive `(< ,var ,lim) `(<= ,var ,lim))
                                            (if inclusive `(> ,var ,lim) `(>= ,var ,lim)))
                                       (go zl-sys::%loop-end))))
                   (let ((step (if down `(- ,var ,stp) `(+ ,var ,stp))))
                     (if (group-p)
                         (progn (push (cons var step) group-step)
                                (if test (push test group-after)))
                         (progn (add-first (if test (list test) nil))
                                (add-step (cons `(setq ,var ,step) (if test (list test) nil)))))))))
             ;; 集める句：集める変数（into がなければ既定の結果の変数）と、リストの末尾の変数
             (accumulator (kind into)
               (let ((var into) (tail nil) (entry nil))
                 (if (null var)
                     (progn
                       (if (null result-var) (setq result-var (gensym "RESULT")))
                       (setq var result-var)
                       (setq default-return result-var)))
                 (dolist (e bound-accumulators)
                   (if (eq (car e) var) (setq entry e)))
                 ;; 同じ変数に、種類の違う集め方（リスト・数の和と数・最大と最小）は混ぜられない（SBCL と同じ。agy のレビュー 0.3 #5）
                 (let ((category (cond ((zl-sys::%loop-keyword-p kind '("SUM" "SUMMING" "COUNT" "COUNTING")) :sum)
                                       ((zl-sys::%loop-keyword-p kind '("MAXIMIZE" "MAXIMIZING" "MINIMIZE" "MINIMIZING")) :minmax)
                                       (t :list))))
                   (if (and entry (not (eq (car (cdr (cdr entry))) category)))
                       (zl-sys::%macro-form-error "LOOP で種類の違う集め方を同じ変数に使っています" kind))
                   (if (null entry) (setq entry (list var (gensym "TAIL") category))))
                 (if (not (member entry bound-accumulators))
                     (progn
                       (setq bound-accumulators (cons entry bound-accumulators))
                       (bind var (if (zl-sys::%loop-keyword-p kind '("SUM" "SUMMING" "COUNT" "COUNTING")) 0 nil))
                       (bind (car (cdr entry)) nil)))
                 (setq tail (car (cdr entry)))
                 (list var tail)))
             (parse-form-or-it (what)
               (if (and it-var (at "IT")) (progn (next) it-var) (need-form what)))
             (parse-accumulation (kind)
               (let* ((form (parse-form-or-it kind))
                      (into (if (at "INTO") (progn (next) (next)) nil))
                      (acc (accumulator kind into))
                      (var (car acc))
                      (tail (car (cdr acc)))
                      (c (gensym)))
                 (skip-type)
                 (cond
                   ((zl-sys::%loop-keyword-p kind '("COLLECT" "COLLECTING"))
                    `(let ((,c (list ,form)))
                       (if ,tail (rplacd ,tail ,c) (setq ,var ,c))
                       (setq ,tail ,c)))
                   ((zl-sys::%loop-keyword-p kind '("APPEND" "APPENDING" "NCONC" "NCONCING"))
                    `(let ((,c ,(if (zl-sys::%loop-keyword-p kind '("APPEND" "APPENDING")) `(copy-list ,form) form)))
                       (if ,c
                           (progn
                             (if ,tail (rplacd ,tail ,c) (setq ,var ,c))
                             (setq ,tail (last ,c))))))
                   ((zl-sys::%loop-keyword-p kind '("SUM" "SUMMING"))
                    `(setq ,var (+ ,var ,form)))
                   ((zl-sys::%loop-keyword-p kind '("COUNT" "COUNTING"))
                    `(if ,form (setq ,var (1+ ,var))))
                   ((zl-sys::%loop-keyword-p kind '("MAXIMIZE" "MAXIMIZING"))
                    `(let ((,c ,form)) (setq ,var (if ,var (max ,var ,c) ,c))))
                   (t
                    `(let ((,c ,form)) (setq ,var (if ,var (min ,var ,c) ,c)))))))
             ;; 本体の句（条件の中に置けるもの）。フォームのリストを返す
             (parse-selectable ()
               (cond
                 ((at "DO" "DOING")
                  (next)
                  (let ((fs nil))
                    (if (not (consp (peek))) (zl-sys::%macro-form-error "LOOP の do の後ろに複合フォームがありません" (peek)))
                    (tagbody
                     next
                       (if (consp (peek)) (progn (setq fs (cons (next) fs)) (go next))))
                    (reverse fs)))
                 ((at "COLLECT" "COLLECTING" "APPEND" "APPENDING" "NCONC" "NCONCING" "SUM" "SUMMING"
                      "COUNT" "COUNTING" "MAXIMIZE" "MAXIMIZING" "MINIMIZE" "MINIMIZING")
                  (list (parse-accumulation (next))))
                 ((at "RETURN")
                  (next)
                  (list `(return-from ,name ,(parse-form-or-it "RETURN"))))
                 ((at "WHEN" "IF" "UNLESS")
                  (list (parse-conditional (next))))
                 (t (zl-sys::%macro-form-error "LOOP の条件の中に置けない句です" (peek)))))
             ;; it は、条件の直後の最初の句の中でだけ使える（CLHS 6.1.6.2。and の後ろと else の後ろでは使えない。
             ;; agy のレビュー 0.3 #5）
             (parse-clause-group (it)
               (setq it-var it)
               (let ((forms (parse-selectable)))
                 ;; 入れ子の条件の and・else の後ろでも、外側の条件の it は使えない（SBCL と同じ。Codex のレビュー 0.3
                 ;; 修正の修正 #2）
                 (setq it-var nil)
                 (tagbody
                  next
                    (if (at "AND")
                        (progn (next) (setq forms (append forms (parse-selectable))) (go next))))
                 forms))
             (parse-conditional (kw)
               ;; 条件の式も、外側の条件の直後の最初の句なら it を使える（SBCL と同じ。Codex のレビュー 0.3 修正 #5）
               (let ((test (parse-form-or-it kw)) (saved it-var) (then nil) (else nil) (it (gensym "IT")))
                 (bind it nil)
                 (setq then (parse-clause-group it))
                 (if (at "ELSE") (progn (next) (setq else (parse-clause-group nil))))
                 (if (at "END") (next))
                 (setq it-var saved)
                 (let ((cond-form (if (zl-sys::%loop-keyword-p kw '("UNLESS")) `(not (setq ,it ,test)) `(setq ,it ,test))))
                   `(if ,cond-form (progn ,@then) (progn ,@else)))))
             (add-body (forms) (setq body (append (reverse forms) body))))
      (if (at "NAMED")
          (progn (next) (setq name (next))))
      (tagbody
       next
         (if (null rest) (go done))
         (cond
           ((at "FOR" "AS") (next) (parse-for))
           ;; with 変数 [型] [= 初期値] {and …}：分解（(a b)・(a . b)・nil）と、and による並列の束縛（初期値をすべて
           ;; 一時変数に入れてから変数を束縛する。CLHS 6.1.2.2。agy のレビュー 0.3 #3）
           ((at "WITH")
            (next)
            (let ((group nil))
              (tagbody
               more
                 (let* ((var (need-form "WITH")) (type (skip-type var)))
                   (if (at "=")
                       (progn (next) (setq group (cons (list var (need-form "WITH") (gensym "WITH")) group)))
                       ;; 初期値がなければ、パターンの変数ごとに型による既定値（(a b) of-type fixnum は 0 と 0。
                       ;; SBCL の loop-make-var と同じ。Codex のレビュー 0.3 修正 #4）
                       (setq group (cons (list var nil nil type) group))))
                 (if (at "AND") (progn (next) (go more))))
              (setq group (reverse group))
              (if (cdr group)
                  (progn
                    (check-group-vars group)
                    (dolist (g group) (if (car (cdr (cdr g))) (bind (car (cdr (cdr g))) (car (cdr g)))))
                    (dolist (g group)
                      (if (car (cdr (cdr g)))
                          (bind-destructuring (car g) (car (cdr (cdr g))))
                          (bind-defaults (car g) (car (cdr (cdr (cdr g))))))))
                  (if (car (cdr (cdr (car group))))
                      (bind-destructuring (car (car group)) (car (cdr (car group))))
                      (bind-defaults (car (car group)) (car (cdr (cdr (cdr (car group))))))))))
           ((at "REPEAT")
            (next)
            (let ((c (gensym "COUNT")))
              (bind c (need-form "REPEAT"))
              (add-first (list `(if (<= ,c 0) (go zl-sys::%loop-end))))
              (add-step (list `(setq ,c (1- ,c)) `(if (<= ,c 0) (go zl-sys::%loop-end))))))
           ((at "INITIALLY")
            (next)
            (tagbody
             more
               (if (consp (peek)) (progn (setq prologue (cons (next) prologue)) (go more)))))
           ((at "FINALLY")
            (next)
            (tagbody
             more
               (if (consp (peek)) (progn (setq epilogue (cons (next) epilogue)) (go more)))))
           ((at "WHILE") (next) (add-body (list `(if (not ,(need-form "WHILE")) (go zl-sys::%loop-end)))))
           ((at "UNTIL") (next) (add-body (list `(if ,(need-form "UNTIL") (go zl-sys::%loop-end)))))
           ((at "ALWAYS")
            (next)
            (setq default-return t)
            (add-body (list `(if (not ,(need-form "ALWAYS")) (return-from ,name nil)))))
           ((at "NEVER")
            (next)
            (setq default-return t)
            (add-body (list `(if ,(need-form "NEVER") (return-from ,name nil)))))
           ((at "THEREIS")
            (next)
            (let ((g (gensym)))
              (add-body (list `(let ((,g ,(need-form "THEREIS"))) (if ,g (return-from ,name ,g)))))))
           ((at "DO" "DOING" "COLLECT" "COLLECTING" "APPEND" "APPENDING" "NCONC" "NCONCING" "SUM" "SUMMING"
                "COUNT" "COUNTING" "MAXIMIZE" "MAXIMIZING" "MINIMIZE" "MINIMIZING" "RETURN" "WHEN" "IF" "UNLESS")
            (add-body (parse-selectable)))
           ;; CLHS の句はすべて上で扱う。ここに来るのは書き間違いか位置の誤り（先頭でない named など）で、SBCL と同じ
           ;; program-error（Codex のレビュー P25 4回目 #3・5回目 #6）
           (t (zl-sys::%macro-form-error "LOOP の句が正しくありません" (peek))))
         (go next)
       done)
      `(block ,name
         (let* ,(reverse bindings)
           (tagbody
              ,@(reverse prologue)
              ,@(reverse first-code)
            ,body-tag
              ,@(reverse body)
              ,@(reverse step-code)
              (go ,body-tag)
            zl-sys::%loop-end
              ,@(reverse epilogue)
              (return-from ,name ,default-return)))))))


;;; ---------------------------------------------------------------------------
;;; 列・リスト・集合（Phase 21。CLHS 14 章・17 章）
;;; find・position・remove・sort などの列の関数は Zig（seqfns.zig）。ここには、リスト・集合・木の関数と、
;;; それらを使うマクロ（pushnew・remf）、列の場所（elt・subseq）を書く。
;;; 集合の関数の結果の順序は、SBCL 2.6.7 と同じにする（CLHS では処理系依存）。

(defsetf elt zl-sys::%set-elt)
(defsetf subseq (sequence start &optional end) (new)
  `(progn (replace ,sequence ,new :start1 ,start :end1 ,end) ,new))

(defun identity (object) object)

(defun complement (function)
  (lambda (&rest arguments) (not (apply function arguments))))

(defun constantly (value)
  (lambda (&rest arguments) (declare (ignore arguments)) value))

(defun acons (key datum alist) (cons (cons key datum) alist))

(defun pairlis (keys data &optional alist)
  ;; SBCL 2.6.7 と同じく、前の組から順に alist の前に積む（結果は逆順）
  (do ((k keys (cdr k)) (d data (cdr d)) (result alist))
      ((or (endp k) (endp d))
       (if (or k d) (zl-sys::%macro-form-error "PAIRLIS のキーと値の数が違います" (list keys data)))
       result)
    (setq result (acons (car k) (car d) result))))

(defun copy-alist (alist)
  (mapcar (lambda (x) (if (consp x) (cons (car x) (cdr x)) x)) alist))

(defun copy-tree (tree)
  (if (consp tree) (cons (copy-tree (car tree)) (copy-tree (cdr tree))) tree))

(defun revappend (list tail)
  (do ((x list (cdr x)) (result tail (cons (car x) result)))
      ((endp x) result)))

(defun nreconc (list tail)
  (nconc (nreverse list) tail))

;; butlast・nbutlast はドット対で終わるリストも受け付ける（cons の数で数える。CLHS butlast。Codex のレビュー P21 #7）
(defun zl-sys::%cons-count (list)
  (do ((x list (cdr x)) (n 0 (1+ n)))
      ((atom x) n)))

;; n は負でない整数。0 ならドット対の末尾も保つ（SBCL と同じ。Codex のレビュー 0.3 #7・#10）
(defun butlast (list &optional (n 1))
  (if (not (and (integerp n) (>= n 0))) (zl-sys::%type-error n 'unsigned-byte))
  (if (eql n 0) (return-from butlast (copy-list list)))
  (let ((len (zl-sys::%cons-count list)))
    (if (<= len n)
        nil
        (let ((head nil) (tail nil) (x list))
          (dotimes (i (- len n) head)
            (let ((c (cons (car x) nil)))
              (if tail (rplacd tail c) (setq head c))
              (setq tail c x (cdr x))))))))

(defun nbutlast (list &optional (n 1))
  (if (not (and (integerp n) (>= n 0))) (zl-sys::%type-error n 'unsigned-byte))
  (if (eql n 0) (return-from nbutlast list))
  (let ((len (zl-sys::%cons-count list)))
    (if (<= len n)
        nil
        (progn (rplacd (nthcdr (- len n 1) list) nil) list))))

(defun tailp (object list)
  (do ((x list (cdr x)))
      ((atom x) (eql x object))
    (if (eql x object) (return t))))

(defun ldiff (list object)
  (let ((head nil) (tail nil))
    (do ((x list (cdr x)))
        ((atom x)
         ;; ドット対の終わりが object でなければ、それも残す
         (if (and x (not (eql x object)))
             (if tail (rplacd tail x) (setq head x)))
         head)
      (if (eql x object) (return head))
      (let ((c (cons (car x) nil)))
        (if tail (rplacd tail c) (setq head c))
        (setq tail c)))))

;; 写像（CLHS mapl・maplist・mapcon）：関数にリストの残りの部分を渡す
(defun mapl (function list &rest more-lists)
  (do ((lists (cons list more-lists) (zl-sys::%cdrs lists)))
      ((zl-sys::%any-endp lists) list)
    (apply function lists)))

(defun maplist (function list &rest more-lists)
  (let ((head nil) (tail nil))
    (do ((lists (cons list more-lists) (zl-sys::%cdrs lists)))
        ((zl-sys::%any-endp lists) head)
      (let ((c (cons (apply function lists) nil)))
        (if tail (rplacd tail c) (setq head c))
        (setq tail c)))))

(defun mapcon (function list &rest more-lists)
  (apply #'nconc (apply #'maplist function list more-lists)))

;; 木（CLHS subst・sublis・tree-equal）。変わらない部分は元の木を共有する
(defun zl-sys::%subst (new pred tree key)
  (cond ((funcall pred (if key (funcall key tree) tree)) new)
        ((atom tree) tree)
        (t (let ((a (zl-sys::%subst new pred (car tree) key))
                 (d (zl-sys::%subst new pred (cdr tree) key)))
             (if (and (eq a (car tree)) (eq d (cdr tree))) tree (cons a d))))))

(defun zl-sys::%test-function (test test-not)
  (cond ((and test test-not) (zl-sys::%macro-form-error ":test と :test-not は同時に指定できません" (list test test-not)))
        (test-not (lambda (a b) (not (funcall test-not a b))))
        (test test)
        (t #'eql)))

(defun subst (new old tree &key key test test-not)
  (let ((f (zl-sys::%test-function test test-not)))
    (zl-sys::%subst new (lambda (x) (funcall f old x)) tree key)))

(defun subst-if (new predicate tree &key key)
  (zl-sys::%subst new predicate tree key))

(defun subst-if-not (new predicate tree &key key)
  (zl-sys::%subst new (complement predicate) tree key))

;; nsubst の仲間は、木の car・cdr を書き換える（根そのものを置き換えるときは new を返す。CLHS nsubst。
;; Codex のレビュー P21 #3）。cdr の向きは繰り返しでたどる（長いリストでも深い再帰にしない）
(defun zl-sys::%nsubst (new pred tree key)
  (cond ((funcall pred (if key (funcall key tree) tree)) new)
        ((atom tree) tree)
        (t (let ((x tree))
             (loop
               (rplaca x (zl-sys::%nsubst new pred (car x) key))
               (let ((d (cdr x)))
                 (cond ((funcall pred (if key (funcall key d) d)) (rplacd x new) (return))
                       ((atom d) (return))
                       (t (setq x d))))))
           tree)))

(defun nsubst (new old tree &key key test test-not)
  (let ((f (zl-sys::%test-function test test-not)))
    (zl-sys::%nsubst new (lambda (x) (funcall f old x)) tree key)))

(defun nsubst-if (new predicate tree &key key)
  (zl-sys::%nsubst new predicate tree key))

(defun nsubst-if-not (new predicate tree &key key)
  (zl-sys::%nsubst new (complement predicate) tree key))

(defun sublis (alist tree &key key test test-not)
  (let ((f (zl-sys::%test-function test test-not)))
    (labels ((walk (x)
               (let ((pair (assoc (if key (funcall key x) x) alist :test f)))
                 (cond (pair (cdr pair))
                       ((atom x) x)
                       (t (let ((a (walk (car x))) (d (walk (cdr x))))
                            (if (and (eq a (car x)) (eq d (cdr x))) x (cons a d))))))))
      (walk tree))))

;; nsublis は木の car・cdr を書き換える（CLHS nsublis）
(defun nsublis (alist tree &key key test test-not)
  (let ((f (zl-sys::%test-function test test-not)))
    (labels ((lookup (x) (assoc (if key (funcall key x) x) alist :test f))
             (walk (x)
               (let ((pair (lookup x)))
                 (cond (pair (cdr pair))
                       ((atom x) x)
                       (t (let ((y x))
                            (loop
                              (rplaca y (walk (car y)))
                              (let* ((d (cdr y)) (dp (lookup d)))
                                (cond (dp (rplacd y (cdr dp)) (return))
                                      ((atom d) (return))
                                      (t (setq y d))))))
                          x)))))
      (walk tree))))

(defun tree-equal (tree-1 tree-2 &key test test-not)
  (let ((f (zl-sys::%test-function test test-not)))
    (labels ((walk (a b)
               (cond ((and (consp a) (consp b)) (and (walk (car a) (car b)) (walk (cdr a) (cdr b))))
                     ((or (consp a) (consp b)) nil)
                     ;; 比較の関数の多値を漏らさない（Codex のレビュー P21 #8）
                     (t (if (funcall f a b) t nil)))))
      (walk tree-1 tree-2))))

;; 集合（CLHS 14.1.2）。要素の比較は (funcall test (key x) (key y))
(defun zl-sys::%set-member (item list key test test-not)
  (if key
      (member (funcall key item) list :key key :test (zl-sys::%test-function test test-not))
      (member item list :test (zl-sys::%test-function test test-not))))

(defun adjoin (item list &key key test test-not)
  (if (zl-sys::%set-member item list key test test-not) list (cons item list)))

;; list-2 の要素 item が list-1 にあるか（比較の引数は list-1 の要素が先：CLHS 17.2.1）
(defun zl-sys::%set-member-flipped (item list key test test-not)
  (let ((f (zl-sys::%test-function test test-not)))
    (member (if key (funcall key item) item) list :key key :test (lambda (a b) (funcall f b a)))))

;; 短い方のリストの要素で調べ、長い方のリストの前に積む（長さが同じなら list-2 の要素を list-1 の前に。SBCL 2.6.7 と同じ順序）
(defun union (list-1 list-2 &key key test test-not)
  (cond ((null list-1) list-2)
        ((null list-2) list-1)
        ((< (length list-2) (length list-1))
         (let ((result list-2))
           (dolist (x list-1 result)
             (unless (zl-sys::%set-member x list-2 key test test-not) (setq result (cons x result))))))
        (t
         (let ((result list-1))
           (dolist (x list-2 result)
             (unless (zl-sys::%set-member-flipped x list-1 key test test-not) (setq result (cons x result))))))))

(defun nunion (list-1 list-2 &key key test test-not)
  (union list-1 list-2 :key key :test test :test-not test-not))

(defun intersection (list-1 list-2 &key key test test-not)
  (let ((result nil))
    (if list-2
        (dolist (x list-1)
          (if (zl-sys::%set-member x list-2 key test test-not) (setq result (cons x result)))))
    result))

(defun nintersection (list-1 list-2 &key key test test-not)
  (intersection list-1 list-2 :key key :test test :test-not test-not))

(defun set-difference (list-1 list-2 &key key test test-not)
  (if (null list-2)
      list-1
      (let ((result nil))
        (dolist (x list-1 result)
          (unless (zl-sys::%set-member x list-2 key test test-not) (setq result (cons x result)))))))

(defun nset-difference (list-1 list-2 &key key test test-not)
  (set-difference list-1 list-2 :key key :test test :test-not test-not))

(defun set-exclusive-or (list-1 list-2 &key key test test-not)
  (let ((result nil))
    (dolist (x list-1)
      (unless (zl-sys::%set-member x list-2 key test test-not) (setq result (cons x result))))
    (dolist (x list-2)
      (unless (zl-sys::%set-member-flipped x list-1 key test test-not) (setq result (cons x result))))
    result))

(defun nset-exclusive-or (list-1 list-2 &key key test test-not)
  (set-exclusive-or list-1 list-2 :key key :test test :test-not test-not))

(defun subsetp (list-1 list-2 &key key test test-not)
  (dolist (x list-1 t)
    (unless (zl-sys::%set-member x list-2 key test test-not) (return nil))))

;; (pushnew 要素 場所 &key key test test-not)：場所のリストになければ前に加える
(defmacro pushnew (&environment env item place &rest keys)
  (let ((g (gensym)))
    (when (symbolp place) (setq place (macroexpand place env)))
    (if (symbolp place)
        `(let ((,g ,item)) (setq ,place (adjoin ,g ,place ,@keys)))
        (destructuring-bind (temps vals stores store-form access) (zl-sys::%setf-expansion place env)
          `(let* ((,g ,item) ,@(zl-sys::%zip temps vals) (,(car stores) (adjoin ,g ,access ,@keys)))
             ,store-form)))))

;; (remf 場所 指示子)：属性リストから指示子の組を除く。除いたら T
(defun zl-sys::%remf (plist indicator)
  ;; 新しい属性リストと、除いたかどうか
  (do ((x plist (cddr x)) (prev nil x))
      ((atom x) (values plist nil))
    (when (eq (car x) indicator)
      (if prev
          (progn (rplacd (cdr prev) (cddr x)) (return (values plist t)))
          (return (values (cddr x) t))))))

;; 評価の順序：場所の部分のフォーム、指示子、場所の読み出し（CLHS 5.1.1.1。Codex のレビュー P21 #4）
(defmacro remf (&environment env place indicator)
  (destructuring-bind (temps vals stores store-form access) (zl-sys::%setf-expansion place env)
    (let ((removed (gensym)) (ind (gensym)))
      `(let* (,@(zl-sys::%zip temps vals) (,ind ,indicator))
         (multiple-value-bind (,(car stores) ,removed) (zl-sys::%remf ,access ,ind)
           ,store-form
           ,removed)))))

;; (merge 型 列1 列2 述語 &key key)：安定に併合する（同じなら列1 の要素が先）
(defun merge (result-type sequence-1 sequence-2 predicate &key key)
  (let ((a (coerce sequence-1 'list)) (b (coerce sequence-2 'list)) (result nil))
    (loop
      (cond ((null a) (return))
            ((null b) (return))
            ((funcall predicate (if key (funcall key (car b)) (car b)) (if key (funcall key (car a)) (car a)))
             (setq result (cons (car b) result) b (cdr b)))
            (t (setq result (cons (car a) result) a (cdr a)))))
    (coerce (nreconc result (if a a b)) result-type)))

;;; ---------------------------------------------------------------------------
;;; Phase 22：パッケージ（CLHS 11 章。関数は src/primitives/packages.zig）

;; (in-package 名前)：*package* を名前のパッケージにする。コンパイル時にも評価する（後のフォームの読み方が変わる）
(defmacro in-package (name)
  `(eval-when (:compile-toplevel :load-toplevel :execute)
     (setq *package* (zl-sys::%find-package-or-lose ,(string name)))))

;; defpackage のオプションの名前（文字列指定子）を文字列にする
(defun zl-sys::%defpackage-names (option)
  (mapcar #'string (cdr option)))

;; 名前の集まりが互いに重ならないことを確かめる（CLHS defpackage）
(defun zl-sys::%defpackage-disjoint (what-a a what-b b)
  (dolist (x a)
    (when (member x b :test #'string=)
      (zl-sys::%macro-form-error
       (concatenate 'string "DEFPACKAGE の " what-a " と " what-b " に同じ名前があります") x))))

;; (defpackage 名前 オプション...)：:nicknames :use :shadow :shadowing-import-from :import-from :intern :export
;; :documentation :size、SBCL 2.6.7 の拡張 :local-nicknames。:use がなければ何も use しない（SBCL と同じ）
(defmacro defpackage (name &rest options)
  (let ((nicknames nil) (use nil) (use-p nil) (shadow nil) (shadowing-imports nil) (imports nil)
        (interns nil) (exports nil) (local-nicknames nil) (doc-p nil) (size-p nil))
    (dolist (opt options)
      (unless (and (consp opt) (keywordp (car opt)))
        (zl-sys::%macro-form-error "DEFPACKAGE のオプションが正しくありません" opt))
      (case (car opt)
        (:nicknames (setq nicknames (append nicknames (zl-sys::%defpackage-names opt))))
        (:use (setq use-p t use (append use (zl-sys::%defpackage-names opt))))
        (:shadow (setq shadow (append shadow (zl-sys::%defpackage-names opt))))
        (:shadowing-import-from
         ;; パッケージの指定がなければエラー（agy のレビュー 0.3 #13）
         (unless (consp (cdr opt)) (zl-sys::%macro-form-error "DEFPACKAGE の :shadowing-import-from にパッケージがありません" opt))
         (push (cons (string (cadr opt)) (mapcar #'string (cddr opt))) shadowing-imports))
        (:import-from
         ;; パッケージの指定がなければエラー（agy のレビュー 0.3 #13）
         (unless (consp (cdr opt)) (zl-sys::%macro-form-error "DEFPACKAGE の :import-from にパッケージがありません" opt))
         (push (cons (string (cadr opt)) (mapcar #'string (cddr opt))) imports))
        (:intern (setq interns (append interns (zl-sys::%defpackage-names opt))))
        (:export (setq exports (append exports (zl-sys::%defpackage-names opt))))
        (:local-nicknames
         (dolist (pair (cdr opt))
           (unless (and (consp pair) (consp (cdr pair)) (null (cddr pair)))
             (zl-sys::%macro-form-error "DEFPACKAGE の :local-nicknames の指定が正しくありません" pair))
           (push (cons (string (car pair)) (string (cadr pair))) local-nicknames)))
        (:documentation
         (when doc-p (zl-sys::%macro-form-error "DEFPACKAGE の :documentation は1回だけ指定できます" opt))
         ;; 引数はちょうど1つの文字列（SBCL 2.6.7：個数の誤りは program-error、文字列でなければ type-error。
         ;; Codex のレビュー P22 #6）
         (unless (and (consp (cdr opt)) (null (cddr opt)))
           (zl-sys::%macro-form-error "DEFPACKAGE の :documentation には文字列を1つ指定します" opt))
         (unless (stringp (cadr opt)) (zl-sys::%type-error (cadr opt) 'string))
         (setq doc-p t))
        (:size
         (when size-p (zl-sys::%macro-form-error "DEFPACKAGE の :size は1回だけ指定できます" opt))
         (unless (and (consp (cdr opt)) (null (cddr opt)) (integerp (cadr opt)) (>= (cadr opt) 0))
           (zl-sys::%macro-form-error "DEFPACKAGE の :size には負でない整数を1つ指定します" opt))
         (setq size-p t))
        (t (zl-sys::%macro-form-error "DEFPACKAGE の知らないオプションです" opt))))
    (let ((shadowing-names (mapcan (lambda (s) (copy-list (cdr s))) shadowing-imports))
          (import-names (mapcan (lambda (s) (copy-list (cdr s))) imports)))
      (zl-sys::%defpackage-disjoint ":shadow" shadow ":shadowing-import-from" shadowing-names)
      (zl-sys::%defpackage-disjoint ":shadow" shadow ":import-from" import-names)
      (zl-sys::%defpackage-disjoint ":shadow" shadow ":intern" interns)
      (zl-sys::%defpackage-disjoint ":shadowing-import-from" shadowing-names ":import-from" import-names)
      (zl-sys::%defpackage-disjoint ":shadowing-import-from" shadowing-names ":intern" interns)
      (zl-sys::%defpackage-disjoint ":import-from" import-names ":intern" interns)
      (zl-sys::%defpackage-disjoint ":intern" interns ":export" exports))
    `(eval-when (:compile-toplevel :load-toplevel :execute)
       (zl-sys::%package-doc ,(cadr (assoc :documentation options))
         (zl-sys::%defpackage ,(string name) ',nicknames ',use ',use-p ',shadow
                            ',(reverse shadowing-imports) ',(reverse imports) ',interns ',exports
                            ',(reverse local-nicknames))))))

;; (do-symbols (変数 &optional パッケージ 結果) 本体...)：アクセスできるシンボルを1つずつ
(defmacro do-symbols ((var &optional (package '*package*) result) &body body)
  `(dolist (,var (zl-sys::%package-symbols ,package :accessible) ,result) ,@body))

;; (do-external-symbols (変数 &optional パッケージ 結果) 本体...)：外部シンボルを1つずつ
(defmacro do-external-symbols ((var &optional (package '*package*) result) &body body)
  `(dolist (,var (zl-sys::%package-symbols ,package :external) ,result) ,@body))

;; (do-all-symbols (変数 &optional 結果) 本体...)：すべてのパッケージにあるシンボル（同じシンボルが何度も現れてよい）
(defmacro do-all-symbols ((var &optional result) &body body)
  `(dolist (,var (zl-sys::%all-package-symbols) ,result) ,@body))

;;; ---------------------------------------------------------------------------
;;; Phase 23：ストリーム（CLHS 21 章。関数は src/primitives/streams.zig）

;; (with-open-file (変数 ファイル オプション...) 本体...)：抜けるときに閉じる（エラー・脱出で抜けたら :abort t）
(defmacro with-open-file ((var filespec &rest options) &body body)
  (let ((abortp (gensym "ABORTP")))
    `(let ((,var (open ,filespec ,@options)) (,abortp t))
       ,@(zl-sys::%body-declarations body)
       (unwind-protect
            (multiple-value-prog1 (progn ,@(zl-sys::%body-forms body)) (setq ,abortp nil))
         (when ,var (close ,var :abort ,abortp))))))

;; (with-open-stream (変数 ストリーム) 本体...)
(defmacro with-open-stream ((var stream) &body body)
  (let ((abortp (gensym "ABORTP")))
    `(let ((,var ,stream) (,abortp t))
       ,@(zl-sys::%body-declarations body)
       (unwind-protect
            (multiple-value-prog1 (progn ,@(zl-sys::%body-forms body)) (setq ,abortp nil))
         (when ,var (close ,var :abort ,abortp))))))

;; (with-output-to-string (変数 &optional 文字列 &key element-type) 本体...)：書いた文字列を返す。
;; 文字列（fill-pointer のある文字列に書き足す形）は未実装
(defmacro with-output-to-string ((var &optional string &key element-type) &body body)
  (declare (ignore element-type))
  (when string
    (zl-sys::%unimplemented-error "WITH-OUTPUT-TO-STRING に文字列を渡すのは未実装です" string))
  `(let ((,var (make-string-output-stream)))
     ,@(zl-sys::%body-declarations body)
     (unwind-protect
          (progn ,@(zl-sys::%body-forms body) (get-output-stream-string ,var))
       (close ,var))))

;; (with-input-from-string (変数 文字列 &key start end index) 本体...)：:index は未実装
(defmacro with-input-from-string ((var string &key (start 0) end index) &body body)
  (when index
    (zl-sys::%unimplemented-error "WITH-INPUT-FROM-STRING の :index は未実装です" index))
  `(let ((,var (make-string-input-stream ,string ,start ,end)))
     ,@(zl-sys::%body-declarations body)
     (unwind-protect
          (progn ,@(zl-sys::%body-forms body))
       (close ,var))))

;; (formatter 制御文字列)：(funcall 関数 ストリーム 引数...) で format と同じに書き、残りの引数を返す関数（CLHS formatter。Phase 24）
(defmacro formatter (control-string)
  `(function (lambda (stream &rest args)
               (zl-sys::%format-rest stream ,control-string args))))

;; (setf (readtable-case readtable) 値)（Phase 24）
(defsetf readtable-case zl-sys::%set-readtable-case)

;; (with-standard-io-syntax 本体...)：印字と読み取りの変数を標準の値に束縛する（CLHS with-standard-io-syntax。Phase 24）
(defmacro with-standard-io-syntax (&body body)
  `(let ((*package* (find-package "COMMON-LISP-USER"))
         (*print-array* t) (*print-base* 10) (*print-case* :upcase) (*print-circle* nil) (*print-escape* t)
         (*print-gensym* t) (*print-length* nil) (*print-level* nil) (*print-lines* nil) (*print-miser-width* nil)
         (*print-pprint-dispatch* zl-sys::*standard-pprint-dispatch-table*)
         (*print-pretty* nil) (*print-radix* nil) (*print-readably* t) (*print-right-margin* nil)
         (*read-base* 10) (*read-default-float-format* 'single-float) (*read-eval* t) (*read-suppress* nil)
         (*readtable* zl-sys::*standard-readtable*))
     ,@body))

;; pretty printer（Phase 24）。(pprint-logical-block (stream-symbol object &key prefix per-line-prefix suffix) 本体...)
;; 本体は (lambda (stream list state) …) にして zl-sys::%pprint-logical-block に渡す。pprint-pop と
;; pprint-exit-if-list-exhausted は、その lambda が束縛する zl-sys::%pp-list・%pp-state と block zl-sys::%pp-block を使う
;; （macrolet がないため。入れ子にしても内側の束縛が見える）。object がなければ %pp-list は zl-sys::%no-list
(defmacro pprint-logical-block ((stream-symbol object &key (prefix nil prefix-p) (per-line-prefix nil per-line-p) (suffix ""))
                                &body body)
  (when (and prefix-p per-line-p)
    ;; 指定の誤り（未実装ではない）。SBCL 2.6.7 と同じ simple-error（Codex のレビュー P25 4回目 #3）
    (zl-sys::%macro-simple-error "PPRINT-LOGICAL-BLOCK に :prefix と :per-line-prefix の両方は指定できません" prefix))
  (let ((stream-var (cond ((null stream-symbol) '*standard-output*)
                          ((eq stream-symbol t) '*terminal-io*)
                          (t stream-symbol))))
    `(zl-sys::%pprint-logical-block
      ,stream-symbol ,(if object object ''zl-sys::%no-list)
      ,(if per-line-p per-line-prefix prefix) ,(if per-line-p t nil) ,suffix
      (lambda (,stream-var zl-sys::%pp-list zl-sys::%pp-state)
        (declare (ignorable ,stream-var zl-sys::%pp-list zl-sys::%pp-state))
        (block zl-sys::%pp-block ,@body))
      ,(if object t nil))))

(defmacro pprint-exit-if-list-exhausted ()
  '(when (or (null zl-sys::%pp-list) (eq zl-sys::%pp-list 'zl-sys::%no-list))
     (return-from zl-sys::%pp-block nil)))

(defmacro pprint-pop ()
  '(if (eq zl-sys::%pp-list 'zl-sys::%no-list)
       (if (zl-sys::%pprint-length-check* zl-sys::%pp-state) nil (return-from zl-sys::%pp-block nil))
       (if (zl-sys::%pprint-length-check zl-sys::%pp-list zl-sys::%pp-state)
           (pop zl-sys::%pp-list)
           (return-from zl-sys::%pp-block nil))))

;;; ---------------------------------------------------------------------------
;;; Phase 25：condition・handler・restart（CLHS 9 章。詳細設計 §9）
;;; condition と restart は record（Zig の zl-sys::%make-record。src/primitives/conditions.zig）で表し、CLOS（Phase 27）で
;;; instance にまとめる。クラスの記述は simple-vector で、クラスの名前のシンボルの属性 zl-sys::%class に置く：
;;;   #(名前 CPL 直接の上位 スロット report 既定の initarg 直接のスロット)
;;;   CPL は自身を含む上位のクラスの名前のリスト（具体的な方から。位置 0・1 は Zig の typep と印字が読む）、
;;;   スロットは (名前 initarg のリスト initform の関数か NIL) のリスト（上位のクラスのスロットを含む。値のベクタの順）、
;;;   report は文字列・関数・NIL、既定の initarg は (initarg 関数 …)。
;;; handler：zl-sys::*handler-clusters* は cluster（((型 . 関数) …)）のリスト（新しい順）。handler-bind が動的に束縛する。
;;; restart：zl-sys::*restart-clusters* は cluster（restart のリスト）のリスト。restart-bind が動的に束縛する。
;;; どちらも動的束縛なので、非局所脱出で抜けると一緒に戻る。
;;; Zig で見つけたエラー（th.signal）は、handler・restart があるときだけ zl-sys::%signal-zig-error で condition にして通知する
;;; （受け止められなければ、Zig の側でトップレベルへ戻る。報告の文面は今までと同じ）。
;;; 標準の condition の report の文面は SBCL 2.6.7 に合わせる。

(defvar zl-sys::*handler-clusters* nil)
(defvar zl-sys::*compiler-handlers* nil)
(defvar zl-sys::*restart-clusters* nil)
(defvar *debugger-hook* nil)

;; CLHS 25.1.1
(defvar - nil)
(defvar + nil)
(defvar ++ nil)
(defvar +++ nil)
(defvar * nil)
(defvar ** nil)
(defvar *** nil)
(defvar / nil)
(defvar // nil)
(defvar /// nil)
(defvar *break-on-signals* nil)

(export (intern "UNIMPLEMENTED" "ZILISP") "ZILISP")

;; CL-USER にだけ取り込む。CL を use する他のパッケージでは同名の関数を定義できる。
(export (list (intern "EXIT" "ZILISP") (intern "QUIT" "ZILISP")) "ZILISP")
(import '(zilisp:exit zilisp:quit) "CL-USER")

(defun zilisp:exit (&key code abort timeout)
  (unless (typep code '(or null (signed-byte 32)))
    (zl-sys::%type-error code '(or null (signed-byte 32))))
  (unless (typep timeout '(or real null))
    (zl-sys::%type-error timeout '(or real null)))
  (zl-sys::%exit code abort))

(defun zilisp:quit (&key recklessly-p (unix-status 0))
  (zilisp:exit :code unix-status :abort recklessly-p))

;; クラスの記述。なければ（errorp が真なら）simple-type-error（SBCL 2.6.7 と同じ文面）
(defun zl-sys::%find-class (name &optional (errorp t))
  (let ((class (if (and name (symbolp name)) (get name 'zl-sys::%class) nil)))
    (cond (class class)
          (errorp (error 'simple-type-error
                         :datum name :expected-type '(satisfies zl-sys::%condition-class-name-p)
                         :format-control "~S does not designate a condition class."
                         :format-arguments (list name)))
          (t nil))))

(defun zl-sys::%condition-class-name-p (name)
  (let ((class (zl-sys::%find-class name nil)))
    (if (and class (member 'condition (svref class 1))) t nil)))

;; CPL：深さ優先・左から右に並べ、重なりは最後のものを残す（菱形の継承で共通の上位を後ろに置く）
(defun zl-sys::%compute-cpl (name supers)
  (let ((all (cons name (mapcan (lambda (s) (copy-list (svref (zl-sys::%find-class s) 1))) supers)))
        (result nil))
    (do ((x all (cdr x)))
        ((null x) (nreverse result))
      (unless (member (car x) (cdr x)) (push (car x) result)))))

;; 上位のクラスから順に、スロットを名前でまとめる（initarg は合わせ、initform は具体的なクラスのものを使う）
(defun zl-sys::%effective-slots (cpl)
  (let ((slots nil))
    (dolist (cname (reverse cpl))
      (dolist (d (svref (zl-sys::%find-class cname) 6))
        (let ((e (assoc (car d) slots)))
          (if e
              (progn
                (dolist (a (cadr d)) (unless (member a (cadr e)) (setf (cadr e) (append (cadr e) (list a)))))
                (when (fourth d) (setf (fourth e) (fourth d)))
                (if (caddr d) (setf (caddr e) (caddr d))))
              (setq slots (append slots (list (list (car d) (copy-list (cadr d)) (caddr d) (fourth d)))))))))
    slots))

(defun zl-sys::%effective-default-initargs (cpl)
  (let ((result nil))
    (dolist (cname cpl)
      (do ((x (svref (zl-sys::%find-class cname) 5) (cddr x)))
          ((null x))
        (unless (zl-sys::%plist-has result (car x))
          (setq result (append result (list (car x) (cadr x)))))))
    result))

(defun zl-sys::%plist-has (plist key)
  (do ((x plist (cddr x)))
      ((null x) nil)
    (if (eq (car x) key) (return t))))

;; クラスを定義する（define-condition の展開先）。direct-slots は (名前 initarg のリスト initform の関数か NIL) のリスト
(defun zl-sys::%define-condition-class (name parents direct-slots report default-initargs)
  (let ((old (get name 'zl-sys::%class)))
    (when (or (get name 'zl-sys::%builtin-class)
              (and old (not (member 'condition (svref old 1)))
                   (not (and (eq name 'restart) (null parents)))))
      (error "Cannot change the kind of class ~S." name)))
  (let* ((supers (cond (parents parents) ((member name '(condition restart)) nil) (t '(condition))))
         (class (vector name nil supers nil report default-initargs direct-slots)))
    (dolist (s supers)
      (unless (member 'condition (svref (zl-sys::%find-class s) 1))
        (error "Not a condition superclass: ~S." s)))
    (setf (get name 'zl-sys::%class) class)
    (setf (svref class 1) (zl-sys::%compute-cpl name supers))
    (setf (svref class 3) (zl-sys::%effective-slots (svref class 1)))
    (setf (svref class 5) (zl-sys::%effective-default-initargs (svref class 1)))
    name))

;; initarg のリスト keys のどれかの値（最初に現れたもの）。なければ zl-sys::%missing
(defun zl-sys::%initarg-value (initargs keys)
  (do ((x initargs (cddr x)))
      ((null x) 'zl-sys::%missing)
    (if (member (car x) keys) (return (cadr x)))))

(defun make-condition (type &rest initargs)
  (let* ((class (zl-sys::%find-class type))
         (slots (svref class 3))
         (defaults (svref class 5))
         (slot-values (make-array (length slots) :initial-element 'zl-sys::%unbound-slot))
         (i 0))
    (unless (member 'condition (svref class 1))
      (error 'simple-type-error
             :datum type :expected-type '(satisfies zl-sys::%condition-class-name-p)
             :format-control "~S does not designate a condition class." :format-arguments (list type)))
    (dolist (s slots)
      (let ((v (zl-sys::%initarg-value initargs (cadr s))))
        (if (eq v 'zl-sys::%missing)
            (let ((d (zl-sys::%initarg-value defaults (cadr s))))
              (cond ((not (eq d 'zl-sys::%missing)) (setf (svref slot-values i) (funcall d)))
                    ((caddr s) (setf (svref slot-values i) (funcall (caddr s))))))
            (setf (svref slot-values i) v)))
      (setq i (1+ i)))
    (zl-sys::%make-record class slot-values)))

(defun zl-sys::%slot-index (class name)
  (let ((i 0))
    (dolist (s (svref class 3) nil)
      (if (eq (car s) name) (return i))
      (setq i (1+ i)))))

;; condition のスロットの値（スロットの reader・accessor の展開先）。type はスロットを持つクラスの名前
(defun zl-sys::%condition-slot (c name type)
  (unless (typep c type) (error 'type-error :datum c :expected-type type))
  (let ((v (svref (zl-sys::%record-slots c) (zl-sys::%slot-index (zl-sys::%record-class c) name))))
    (if (eq v 'zl-sys::%unbound-slot)
        (error 'unbound-slot :name name :instance c)
        v)))

(defun zl-sys::%set-condition-slot (value c name type)
  (unless (typep c type) (error 'type-error :datum c :expected-type type))
  (setf (svref (zl-sys::%record-slots c) (zl-sys::%slot-index (zl-sys::%record-class c) name)) value))

;; スロットの値。値がなければ default（印字に使う）
(defun zl-sys::%slot-or (c name default)
  (let ((i (zl-sys::%slot-index (zl-sys::%record-class c) name)))
    (if i
        (let ((v (svref (zl-sys::%record-slots c) i)))
          (if (eq v 'zl-sys::%unbound-slot) default v))
        default)))

;; (define-condition 名前 (上位 …) (スロット …) オプション …)：スロットのオプションは :initarg・:initform・:reader・
;; :writer・:accessor・:documentation（:type・:allocation は受け付けて使わない）。オプションは :report・:default-initargs・
;; :documentation
(defun zl-sys::%condition-reader-type (name) name)
(defmacro define-condition (name parent-types slot-specs &rest options)
  (let ((slots nil) (functions nil) (report nil) (defaults nil) (guard (gensym)))
    (dolist (spec slot-specs)
      (let ((sname (if (consp spec) (car spec) spec))
            (initargs nil) (initform nil) (has-initform nil) (slot-doc nil))
        (do ((o (if (consp spec) (cdr spec) nil) (cddr o)))
            ((null o))
          (let ((key (car o)) (val (cadr o)))
            (cond ((eq key :initarg) (push val initargs))
                  ((eq key :initform) (setq initform val has-initform t))
                  ((eq key :reader)
                   (push `(defun ,val (condition) (zl-sys::%condition-slot condition ',sname ,guard)) functions))
                  ((eq key :writer)
                   (push `(defun ,val (value condition) (zl-sys::%set-condition-slot value condition ',sname ,guard)) functions))
                  ((eq key :accessor)
                   (push `(defun ,val (condition) (zl-sys::%condition-slot condition ',sname ,guard)) functions)
                   (push `(defun (setf ,val) (value condition) (zl-sys::%set-condition-slot value condition ',sname ,guard))
                         functions))
                  ((eq key :documentation) (setq slot-doc val))
                  ((member key '(:type :allocation)))
                  (t (zl-sys::%macro-form-error "DEFINE-CONDITION のスロットのオプションが正しくありません" spec)))))
        (push `(list ',sname ',(reverse initargs) ,(if has-initform `(lambda () ,initform) nil) ,slot-doc) slots)))
    (dolist (o options)
      (cond ((not (consp o)) (zl-sys::%macro-form-error "DEFINE-CONDITION のオプションが正しくありません" o))
            ((eq (car o) :report)
             (let ((r (cadr o)))
               (setq report (cond ((stringp r) r)
                                  ;; シンボルは定義した場所の字句環境で (function r) として扱う（局所関数を指せる）。
                                  ;; 呼ぶときに探すので、後から defun した関数でもよい（Codex のレビュー P25 12回目）
                                  ((symbolp r)
                                   (let ((c (gensym "C")) (s (gensym "S")))
                                     `(lambda (,c ,s) (funcall (function ,r) ,c ,s))))
                                  (t `(function ,r))))))
            ((eq (car o) :default-initargs)
             (do ((x (cdr o) (cddr x)))
                 ((null x))
               (setq defaults (append defaults (list `',(car x) `(lambda () ,(cadr x)))))))
            ((eq (car o) :documentation))
            (t (zl-sys::%macro-form-error "DEFINE-CONDITION のオプションが正しくありません" o))))
    `(progn
       (zl-sys::%define-condition-class ',name ',parent-types (list ,@(reverse slots)) ,report (list ,@defaults))
       ,@(when (fboundp 'zl-sys::%save-doc)
           `((zl-sys::%save-doc ',name 'type ,(cadr (assoc :documentation options)))))
       (let ((,guard (zl-sys::%condition-reader-type ',name))) ,@(reverse functions))
       ',name)))

;;; 標準の condition 型（CLHS 9.2）。report の文面は SBCL 2.6.7 と同じ

(zl-sys::%define-condition-class 'condition nil nil nil nil)
(define-condition serious-condition (condition) ())
(define-condition error (serious-condition) ())
(define-condition warning (condition) ())
(define-condition style-warning (warning) ())
(define-condition storage-condition (serious-condition) ())

(define-condition simple-condition (condition)
  ((format-control :initarg :format-control :initform nil :reader simple-condition-format-control)
   (format-arguments :initarg :format-arguments :initform nil :reader simple-condition-format-arguments))
  (:report (lambda (condition stream)
             (let ((control (simple-condition-format-control condition)))
               (if control
                   (apply #'format stream control (simple-condition-format-arguments condition)))))))

(define-condition simple-error (simple-condition error) ())
(define-condition simple-warning (simple-condition warning) ())

(define-condition type-error (error)
  ((datum :initarg :datum :reader type-error-datum)
   (expected-type :initarg :expected-type :reader type-error-expected-type))
  (:report (lambda (condition stream)
             (format stream "~@<The value ~@:_~2@T~S ~@:_is not of type ~@:_~2@T~S~:@>"
                     (type-error-datum condition) (type-error-expected-type condition)))))

(define-condition simple-type-error (simple-condition type-error) ())
(define-condition program-error (error) ())
(define-condition control-error (error) ())
(define-condition parse-error (error) ())

(define-condition cell-error (error)
  ((name :initarg :name :reader cell-error-name)))

;; 名前をパッケージ付きで書く（SBCL の print-symbol-with-prefix）
(defun zl-sys::%prin1-with-prefix (name stream)
  (let ((*package* (find-package "KEYWORD")))
    (prin1 name stream)))

(define-condition unbound-variable (cell-error) ()
  (:report (lambda (condition stream)
             (format stream "The variable ~S is unbound." (cell-error-name condition)))))

(define-condition undefined-function (cell-error) ()
  (:report (lambda (condition stream)
             (write-string "The function " stream)
             (zl-sys::%prin1-with-prefix (cell-error-name condition) stream)
             (write-string " is undefined." stream))))

(define-condition unbound-slot (cell-error)
  ((instance :initarg :instance :reader unbound-slot-instance))
  (:report (lambda (condition stream)
             (write-string "The slot " stream)
             (zl-sys::%prin1-with-prefix (cell-error-name condition) stream)
             (format stream " is unbound in the object ~S." (unbound-slot-instance condition)))))

(define-condition arithmetic-error (error)
  ((operation :initarg :operation :initform nil :reader arithmetic-error-operation)
   (operands :initarg :operands :initform nil :reader arithmetic-error-operands))
  (:report (lambda (condition stream)
             (format stream "arithmetic error ~S signalled" (zl-sys::%condition-type condition))
             (if (arithmetic-error-operation condition)
                 (format stream "~%Operation was (~S~{ ~S~})."
                         (arithmetic-error-operation condition) (arithmetic-error-operands condition))))))

(define-condition division-by-zero (arithmetic-error) ())
(define-condition floating-point-overflow (arithmetic-error) ())
(define-condition floating-point-underflow (arithmetic-error) ())
(define-condition floating-point-inexact (arithmetic-error) ())
(define-condition floating-point-invalid-operation (arithmetic-error) ())

(define-condition package-error (error)
  ((package :initarg :package :reader package-error-package)))

(define-condition stream-error (error)
  ((stream :initarg :stream :reader stream-error-stream)))

(define-condition end-of-file (stream-error) ()
  (:report (lambda (condition stream)
             (format stream "end of file on ~S" (stream-error-stream condition)))))

(define-condition reader-error (parse-error stream-error) ())

(define-condition file-error (error)
  ((pathname :initarg :pathname :reader file-error-pathname))
  (:report (lambda (condition stream)
             (format stream "error on file ~S" (file-error-pathname condition)))))

(define-condition print-not-readable (error)
  ((object :initarg :object :reader print-not-readable-object))
  (:report (lambda (condition stream)
             (let ((*print-readably* nil))
               (format stream "~S cannot be printed readably." (print-not-readable-object condition))))))

;; Zilisp の condition 型（Zig で見つけたエラーの説明の文を持つもの。SBCL の SB-INT:SIMPLE-PROGRAM-ERROR などに当たる）
(define-condition zl-sys::compiled-program-error (simple-condition program-error) ())
(define-condition zl-sys::simple-program-error (simple-condition program-error) ())
(define-condition zl-sys::simple-control-error (simple-condition control-error) ())
(define-condition zl-sys::simple-parse-error (simple-condition parse-error) ())
(define-condition zl-sys::simple-reader-error (simple-condition reader-error) ())
(define-condition zl-sys::simple-package-error (simple-condition package-error) ())
(define-condition zl-sys::simple-stream-error (simple-condition stream-error) ())
(define-condition zl-sys::simple-end-of-file (simple-condition end-of-file) ())
(define-condition zl-sys::simple-file-error (simple-condition file-error) ())
(define-condition zl-sys::simple-storage-condition (simple-condition storage-condition) ())
(define-condition zl-sys::simple-print-not-readable (simple-condition print-not-readable) ())
(define-condition zl-sys::simple-arithmetic-error (simple-condition arithmetic-error) ())
;; 未実装の機能（基本設計 §3.1）
;; error の下位にしない（ignore-errors・(handler-case … (error …)) が未実装を黙って受け止めないように。基本設計 §3.1
;; 「黙って別の値を返さない」。2026-11-05 の決定）。serious-condition なので、handler がなければトップレベルまで届く
(define-condition zilisp:unimplemented (simple-condition serious-condition) ())

;; ecase・etypecase などの漏れ（SBCL の SB-KERNEL:CASE-FAILURE と同じ文面）
(define-condition zl-sys::case-failure (type-error)
  ((name :initarg :name :reader zl-sys::case-failure-name)
   (possibilities :initarg :possibilities :reader zl-sys::case-failure-possibilities))
  (:report (lambda (condition stream)
             (format stream "~@<~S fell through ~S expression. ~:_Wanted one of ~:S.~:>"
                     (type-error-datum condition) (zl-sys::case-failure-name condition)
                     (zl-sys::case-failure-possibilities condition)))))

;;; report と印字

(defun zl-sys::%condition-type (c)
  (svref (zl-sys::%record-class c) 0))

;; CPL の具体的な方から、最初に report を持つクラスの report を使う
(defun zl-sys::%report-condition (c stream)
  (let ((report nil))
    (dolist (name (svref (zl-sys::%record-class c) 1))
      (let ((r (svref (zl-sys::%find-class name) 4)))
        (when r
          (setq report r)
          (return))))
    (cond ((stringp report) (write-string report stream))
          (report (funcall report c stream))
          (t (let ((*package* (find-package "COMMON-LISP")))
               (format stream "Condition ~S was signalled." (zl-sys::%condition-type c)))))))

;; 既に pretty stream に書いているときだけ #<…> 自体を深さに数える。
(defun zl-sys::%print-unreadable-object (object stream type identity body)
  (when *print-readably* (error 'print-not-readable :object object))
  (flet ((contents ()
           (when type
             (write (if (zl-sys::%record-p object)
                        (zl-sys::%condition-type object)
                        (class-name (class-of object)))
                    :stream stream :circle nil :level nil :length nil)
             (write-char #\Space stream))
           (when body (funcall body))
           (when identity
             (when (or body (not type)) (write-char #\Space stream))
             (format stream "{~X}" (zl-sys::%object-address object)))))
    (if (zl-sys::%pretty-on-stream-p stream)
        (pprint-logical-block (stream nil :prefix "#<" :suffix ">") (contents))
        (progn (write-string "#<" stream) (contents) (write-char #\> stream))))
  nil)

(defun zl-sys::%print-condition-unreadably (c stream)
  (when (typep c 'type-error)
    (let* ((type (zl-sys::%condition-field-string c 'expected-type))
           (datum (and type (zl-sys::%condition-field-string c 'datum))))
      (when datum
        (return-from zl-sys::%print-condition-unreadably
          (zl-sys::%print-unreadable-object c stream t nil
            (lambda () (format stream "~@<expected-type: ~A ~_datum: ~A~:@>" type datum)))))))
  (let ((name (zl-sys::%slot-or c 'name 'zl-sys::%unbound-slot))
        (control (zl-sys::%slot-or c 'format-control nil)))
    (zl-sys::%print-unreadable-object c stream t t
      (cond ((and (typep c 'cell-error) (not (eq name 'zl-sys::%unbound-slot)))
             (lambda () (princ name stream)))
            ((and control (typep c 'simple-condition))
             (lambda () (write control :stream stream :lines 1)))))))

;; record（condition・restart）と構造体（Phase 26）の印字（Zig の印字の入口が呼ぶ：src/printer/pprint.zig の outputUgly）
(defun zl-sys::%print-record (object stream)
  (cond ((zl-sys::%structure-p object) (zl-sys::%print-structure object stream))
        (*print-readably* (error 'print-not-readable :object object))
        ((typep object 'restart)
         (if *print-escape*
             (zl-sys::%print-unreadable-object object stream t t
               (lambda () (prin1 (restart-name object) stream)))
             (zl-sys::%report-restart object stream)))
        (*print-escape* (zl-sys::%print-condition-unreadably object stream))
        (t (zl-sys::%report-condition object stream))))

;;; restart（CLHS 9.1.4.2）。スロットは 名前・関数・report の関数・interactive の関数・test の関数・関連付けた condition

(zl-sys::%define-condition-class 'restart nil nil nil nil)

(defun zl-sys::%make-restart (name function report interactive test)
  (zl-sys::%make-record (get 'restart 'zl-sys::%class) (vector name function report interactive test nil)))

(defun zl-sys::%restart-slots (restart)
  (unless (typep restart 'restart) (error 'type-error :datum restart :expected-type 'restart))
  (zl-sys::%record-slots restart))

(defun restart-name (restart)
  (svref (zl-sys::%restart-slots restart) 0))

(defun zl-sys::%report-restart (restart stream)
  (let ((report (svref (zl-sys::%restart-slots restart) 2)))
    (if report
        (funcall report stream)
        (format stream "~A" (restart-name restart)))))

;; (restart-bind ((名前 関数 &key :interactive-function :report-function :test-function) …) 本体 …)
(defmacro restart-bind (bindings &body forms)
  `(let ((zl-sys::*restart-clusters*
           (cons (list ,@(mapcar (lambda (b)
                                   (destructuring-bind (name function &key interactive-function report-function test-function) b
                                     `(zl-sys::%make-restart ',name ,function ,report-function ,interactive-function
                                                             ,test-function)))
                                 bindings))
                 zl-sys::*restart-clusters*)))
     ,@forms))

;; condition に関連付けた restart は、その condition を指定したときだけ見える（CLHS 9.1.4.2.4）
(defun zl-sys::%restart-applicable-p (restart condition)
  (let* ((s (zl-sys::%record-slots restart))
         (associated (svref s 5))
         (test (svref s 4)))
    (and (or (null condition) (null associated) (member condition associated))
         (or (null test) (funcall test condition)))))

(defun compute-restarts (&optional condition)
  (let ((result nil))
    (dolist (cluster zl-sys::*restart-clusters*)
      (dolist (r cluster)
        (if (zl-sys::%restart-applicable-p r condition) (push r result))))
    (nreverse result)))

(defun find-restart (identifier &optional condition)
  (if (typep identifier 'restart)
      (if (member identifier (compute-restarts condition)) identifier nil)
      (dolist (r (compute-restarts condition) nil)
        (if (eq (restart-name r) identifier) (return r)))))

;; restart のオブジェクトは、いま有効か（束縛の中にあるか）だけを見る。:test を condition なしで呼び直すと、
;; condition を指定して見つけた restart を拒否してしまう（Codex のレビュー P25 10回目。SBCL 2.6.7 と同じ）
(defun zl-sys::%restart-active-p (restart)
  (dolist (cluster zl-sys::*restart-clusters* nil)
    (if (member restart cluster) (return t))))

(defun zl-sys::%find-restart-or-lose (identifier &optional condition)
  (or (if (typep identifier 'restart)
          (if (zl-sys::%restart-active-p identifier) identifier nil)
          (find-restart identifier condition))
      (error 'zl-sys::simple-control-error :format-control "No restart ~S is active." :format-arguments (list identifier))))

(defun invoke-restart (restart &rest arguments)
  (apply (svref (zl-sys::%record-slots (zl-sys::%find-restart-or-lose restart)) 1) arguments))

(defun invoke-restart-interactively (restart)
  (let* ((s (zl-sys::%record-slots (zl-sys::%find-restart-or-lose restart)))
         (interactive (svref s 3)))
    (apply (svref s 1) (if interactive (funcall interactive) nil))))

(defmacro with-condition-restarts (condition-form restarts-form &body body)
  (let ((c (gensym "CONDITION")) (rs (gensym "RESTARTS")))
    `(let ((,c ,condition-form) (,rs ,restarts-form))
       (unwind-protect
            (progn
              (dolist (r ,rs) (push ,c (svref (zl-sys::%record-slots r) 5)))
              ,@body)
         (dolist (r ,rs) (setf (svref (zl-sys::%record-slots r) 5) (remove ,c (svref (zl-sys::%record-slots r) 5) :count 1)))))))

;; restart-case の節の :report・:interactive・:test の値を関数にする
(defun zl-sys::%restart-case-option (key value)
  (cond ((and (eq key :report) (stringp value)) `(lambda (stream) (write-string ,value stream)))
        (t `(function ,value))))

;; (restart-case フォーム (名前 ラムダリスト [:report r] [:interactive i] [:test t] 本体 …) …)。
;; フォームが error・cerror・signal・warn の呼び出しなら、通知する condition に restart を関連付ける（CLHS restart-case）
(defmacro restart-case (&environment env restartable-form &rest clauses)
  (let ((block (gensym "BLOCK")) (args (gensym "ARGS")) (bindings nil) (bodies nil))
    (dolist (clause clauses)
      (let ((tag (gensym "TAG")) (temp (gensym "TEMP"))
            (name (car clause)) (lambda-list (cadr clause)) (rest (cddr clause))
            (options nil))
        (do () ((not (and (consp rest) (member (car rest) '(:report :interactive :test)) (consp (cdr rest)))))
          (setq options (append options
                                (list (cdr (assoc (car rest) '((:report . :report-function)
                                                               (:interactive . :interactive-function)
                                                               (:test . :test-function))))
                                      (zl-sys::%restart-case-option (car rest) (cadr rest)))))
          (setq rest (cddr rest)))
        (push `(,name (lambda (&rest ,temp) (setq ,args ,temp) (go ,tag)) ,@options) bindings)
        (push tag bodies)
        (push `(return-from ,block (apply (lambda ,lambda-list ,@rest) ,args)) bodies)))
    ;; フォームはマクロを展開してから調べる（CLHS restart-case）
    (let* ((expanded (macroexpand restartable-form env))
           (form (if (and (consp expanded) (member (car expanded) '(error cerror signal warn)))
                     (zl-sys::%restart-case-signaling-form expanded)
                     restartable-form)))
      `(block ,block
         (let ((,args nil))
           (declare (ignorable ,args))
           (tagbody
              (restart-bind ,(reverse bindings)
                (return-from ,block ,form))
              ,@(reverse bodies)))))))

;; (error 指定子 引数 …) などを、condition を作ってから restart を関連付けて通知する形にする。
;; 引数は書いた順に評価する（cerror の継続の制御文字列が先）
(defun zl-sys::%restart-case-signaling-form (form)
  (let ((op (car form)) (c (gensym "CONDITION")) (control (gensym "CONTROL")))
    (if (eq op 'cerror)
        `(let* ((,control ,(cadr form))
                (,c (zl-sys::%coerce-to-condition ,(caddr form) (list ,@(cdddr form)) 'simple-error)))
           (with-condition-restarts ,c (car zl-sys::*restart-clusters*)
             (cerror ,control ,c)))
        `(let ((,c (zl-sys::%coerce-to-condition ,(cadr form) (list ,@(cddr form))
                                                ',(cdr (assoc op '((error . simple-error) (signal . simple-condition)
                                                                   (warn . simple-warning)))))))
           (with-condition-restarts ,c (car zl-sys::*restart-clusters*)
             (,op ,c))))))

(defmacro with-simple-restart ((restart-name format-control &rest format-arguments) &body forms)
  (let ((stream (gensym "STREAM")))
    `(restart-case (progn ,@forms)
       (,restart-name ()
         :report (lambda (,stream) (format ,stream ,format-control ,@format-arguments))
         (values nil t)))))

;; 標準の restart の関数（CLHS 9.2）。abort・muffle-warning は restart がなければ control-error、
;; continue・store-value・use-value は restart がなければ NIL を返す
;; abort の restart が戻ってきたら control-error（CLHS abort。文面は SBCL 2.6.7 と同じ）
(defun abort (&optional condition)
  (invoke-restart (zl-sys::%find-restart-or-lose 'abort condition))
  (error 'zl-sys::simple-control-error
         :format-control "An ABORT restart was found that failed to transfer control dynamically."))

;; muffle-warning の restart が戻ってきても control-error（SBCL 2.6.7 と同じ種類。SBCL の文面は型宣言によるもの）
(defun muffle-warning (&optional condition)
  (invoke-restart (zl-sys::%find-restart-or-lose 'muffle-warning condition))
  (error 'zl-sys::simple-control-error
         :format-control "A MUFFLE-WARNING restart was found that failed to transfer control dynamically."))

(defun continue (&optional condition)
  (let ((r (find-restart 'continue condition)))
    (if r (invoke-restart r) nil)))

(defun store-value (value &optional condition)
  (let ((r (find-restart 'store-value condition)))
    (if r (invoke-restart r value) nil)))

(defun use-value (value &optional condition)
  (let ((r (find-restart 'use-value condition)))
    (if r (invoke-restart r value) nil)))

;;; handler（CLHS 9.1.4.1）

;; (handler-bind ((型 handler) …) 本体 …)：型は評価しない。handler は評価する
(defmacro handler-bind (bindings &body forms)
  `(let ((zl-sys::*handler-clusters*
           (cons (list ,@(mapcar (lambda (b) `(cons ',(car b) ,(cadr b))) bindings))
                 zl-sys::*handler-clusters*)))
     ,@forms))

;; (handler-case フォーム (型 ([変数]) 本体 …) … [(:no-error ラムダリスト 本体 …)])
(defmacro handler-case (form &rest clauses)
  (let ((no-error (assoc :no-error clauses)))
    (if no-error
        (let ((normal-return (gensym "NORMAL-RETURN")) (error-return (gensym "ERROR-RETURN")))
          `(block ,error-return
             (multiple-value-call (lambda ,(cadr no-error) ,@(cddr no-error))
               (block ,normal-return
                 (return-from ,error-return
                   (handler-case (return-from ,normal-return ,form)
                     ,@(remove no-error clauses)))))))
        (let ((block (gensym "BLOCK")) (var (gensym "CONDITION"))
              (bindings nil) (bodies nil))
          (dolist (clause clauses)
            (let ((tag (gensym "TAG")) (temp (gensym "TEMP")))
              (push `(,(car clause) (lambda (,temp) (setq ,var ,temp) (go ,tag))) bindings)
              (push tag bodies)
              (push `(return-from ,block
                       ,(if (cadr clause)
                            `(let ((,(car (cadr clause)) ,var)) ,@(cddr clause))
                            `(let () ,@(cddr clause))))
                    bodies)))
          `(block ,block
             (let ((,var nil))
               (declare (ignorable ,var))
               (tagbody
                  (handler-bind ,(reverse bindings)
                    (return-from ,block ,form))
                  ,@(reverse bodies))))))))

(defmacro ignore-errors (&body forms)
  (let ((c (gensym "CONDITION")))
    `(handler-case (progn ,@forms)
       (error (,c) (values nil ,c)))))

;; エラー報告中にスロットの印字が失敗した場合は、型とアドレスだけを示す。
(defun zl-sys::%condition-field-string (c slot)
  (let ((value (zl-sys::%slot-or c slot 'zl-sys::%unbound-slot)))
    (unless (eq value 'zl-sys::%unbound-slot)
      (ignore-errors (write-to-string value :lines 1 :readably nil :array nil :pretty t)))))

;;; 通知（CLHS 9.1.4）

;; condition の指定子（condition・型の名前と initarg・format の制御文字列と引数）を condition にする
(defun zl-sys::%coerce-to-condition (datum arguments default-type)
  (cond ((typep datum 'condition) datum)
        ((symbolp datum) (apply #'make-condition datum arguments))
        ((or (stringp datum) (functionp datum))
         (make-condition default-type :format-control datum :format-arguments arguments))
        (t (error 'simple-type-error
                  :datum datum :expected-type '(or string function symbol condition)
                  :format-control "~S is not a condition designator." :format-arguments (list datum)))))

;; handler を新しい順に探して呼ぶ。handler を呼ぶ間は、その cluster より外側の handler だけを有効にする（CLHS 9.1.4.1）
(defun zl-sys::%signal (condition)
  (let ((clusters zl-sys::*handler-clusters*))
    (do () ((null clusters))
      ;; マクロ展開のエラーは Resolver が処理する。未実装・資源不足は error の下位でない。
      (when (and (eq clusters zl-sys::*compiler-handlers*) (typep condition 'error))
        (return))
      (let ((cluster (car clusters)))
        (setq clusters (cdr clusters))
        (dolist (h cluster)
          (when (typep condition (car h))
            (let ((zl-sys::*handler-clusters* clusters))
              (funcall (cdr h) condition))))))))

(defun signal (datum &rest arguments)
  (zl-sys::%signal (zl-sys::%coerce-to-condition datum arguments 'simple-condition))
  nil)

(defun error (datum &rest arguments)
  (let ((condition (zl-sys::%coerce-to-condition datum arguments 'simple-error)))
    (zl-sys::%signal condition)
    (invoke-debugger condition)))

(defun cerror (continue-format-control datum &rest arguments)
  (let ((condition (zl-sys::%coerce-to-condition datum arguments 'simple-error)))
    (restart-case (with-condition-restarts condition (car zl-sys::*restart-clusters*)
                    (error condition))
      (continue ()
        :report (lambda (stream) (apply #'format stream continue-format-control arguments))
        nil))))

(defun warn (datum &rest arguments)
  (let ((condition (zl-sys::%coerce-to-condition datum arguments 'simple-warning)))
    (unless (typep condition 'warning)
      (error 'type-error :datum condition :expected-type 'warning))
    (restart-case (with-condition-restarts condition (car zl-sys::*restart-clusters*)
                    (zl-sys::%signal condition)
                    (format *error-output* "~&WARNING: ~A~%" condition))
      (muffle-warning ()
        :report "Skip warning."
        nil))
    nil))

(defun invoke-debugger (condition)
  (let ((hook *debugger-hook*))
    (when hook
      (let ((*debugger-hook* nil))
        (funcall hook condition hook))))
  (zl-sys::%unhandled-condition condition))

;; 停止中の読み取りには、利用者の表と独立した表を使う。
(defvar zl-sys::*debug-readtable* (copy-readtable nil))

;; report の文字列（report の中でエラーが起きても報告を続ける）
(defun zl-sys::%safe-report (condition)
  (handler-case (princ-to-string condition)
    (error () (format nil "（~S の report でエラーが起きました）" (zl-sys::%condition-type condition)))))

;; :test は一度だけ呼び、表示と選択に同じ restart を使う。
(defun zl-sys::%restart-menu (condition)
  (let ((rs (compute-restarts condition)))
    (cons (mapcar (lambda (r)
                    (handler-case (format nil "[~A] ~A" (restart-name r) (princ-to-string r))
                      (error () (format nil "[~A]" (restart-name r)))))
                  rs)
          rs)))

(defun zl-sys::%repl-restart (form restarts)
  (cond ((and (integerp form) (<= 0 form) (< form (length restarts)))
         (nth form restarts))
        ((symbolp form)
         (let ((key (symbol-name form)) (match nil) (ambiguous nil))
           (dolist (r restarts)
             (when (restart-name r)
               (let ((name (symbol-name (restart-name r))))
                 (when (string-equal key name) (return-from zl-sys::%repl-restart r))
                 (when (and (plusp (length key)) (< (length key) (length name))
                            (string-equal key name :end2 (length key)))
                   (if match
                       (unless (eq (restart-name match) (restart-name r)) (setq ambiguous t))
                       (setq match r))))))
           (if ambiguous :ambiguous match)))))

(defun zl-sys::%repl-eval (restarts level)
  (restart-bind ((abort (lambda () (return-from zl-sys::%repl-eval (values)))
                        :report-function
                        (lambda (stream)
                          (if (zerop level)
                              (write-string "トップレベルに戻る" stream)
                              (format stream "デバッガの第~D段に戻る" level)))))
    (multiple-value-bind (form present) (zl-sys::%repl-read)
      (when present
        (let ((r (and restarts (zl-sys::%repl-restart form restarts))))
          (cond ((eq r :ambiguous) (format t "restart の名前が曖昧です。~%"))
                (r (invoke-restart-interactively r))
                (t
                 (setq - form)
                 (let ((results nil))
                   (unwind-protect
                        (progn
                          (setq results (multiple-value-list (eval form)))
                          (setq /// // // / / results *** ** ** * * (car results)))
                     (setq +++ ++ ++ + + -))
                   (dolist (v results) (zl-sys::%repl-print v))))))))))

;; VM の未束縛の変数は値を補ってその命令の続きから再開する。
(defun zl-sys::%repl-unbound (name)
  (loop
    (restart-case (return (zl-sys::%raw-symbol-value name))
      (continue () :report "Retry reading the variable.")
      (use-value (value) :report "Use specified value."
                 :interactive zl-sys::%read-new-value
                 (return value))
      (store-value (value) :report "Set specified value and use it."
                   :interactive zl-sys::%read-new-value
                   (return (set name value))))))

;; Zig で見つけたエラーを condition にして handler に通知する（src/runtime/thread.zig の callSignalHook が呼ぶ）。
;; kind はエラーの種類のキーワード、message は説明、datum・expected は値（なければ zl-sys::%missing）。
;; 受け止められなければ condition を返す。報告と一覧は停止時の入出力の束縛で作る。
(defun zl-sys::%signal-zig-error (kind message datum expected &optional retry-read)
  (let ((condition (zl-sys::%zig-condition kind message datum expected)))
    ;; %repl-unbound が今回の読み出し専用に作った cluster。対話中の別のエラーには見せない。
    ;; Zig に戻って停止している間も関連付けを保つ。再試行では新しい cluster を作る。
    (when retry-read
      (dolist (r (car zl-sys::*restart-clusters*))
        (push condition (svref (zl-sys::%record-slots r) 5))))
    (zl-sys::%signal condition)
    (let ((hook *debugger-hook*))
      (when hook
        (let ((*debugger-hook* nil))
          (funcall hook condition hook))))
    condition))

(defun zl-sys::%zig-condition (kind message datum expected)
  (let* ((has-datum (not (eq datum 'zl-sys::%missing)))
         (has-expected (not (eq expected 'zl-sys::%missing)))
         (control (if has-datum "~A: ~S" "~A"))
         (arguments (if has-datum (list message datum) (list message))))
    (flet ((simple (type &rest initargs)
             (apply #'make-condition type :format-control control :format-arguments arguments initargs)))
      (case kind
        (:type-error
         (if (and (equal message "") has-expected)
             (make-condition 'type-error :datum datum :expected-type expected)
             (simple 'simple-type-error :datum (if has-datum datum nil) :expected-type (if has-expected expected t))))
        (:unbound-variable (make-condition 'unbound-variable :name datum))
        (:undefined-function (make-condition 'undefined-function :name datum))
        (:division-by-zero
         (make-condition 'division-by-zero :operation (if has-expected (car expected) nil)
                                           :operands (if has-expected (cdr expected) nil)))
        (:floating-point-overflow (make-condition 'floating-point-overflow))
        (:floating-point-invalid-operation (make-condition 'floating-point-invalid-operation))
        (:program-error (simple 'zl-sys::simple-program-error))
        ;; FFI パッケージはこのファイルの後で作られる。
        (:foreign-memory-error (simple (find-symbol "FOREIGN-MEMORY-ERROR" "ZILISP-FFI")))
        (:control-error (simple 'zl-sys::simple-control-error))
        (:parse-error (simple 'zl-sys::simple-parse-error))
        (:reader-error (simple 'zl-sys::simple-reader-error :stream (if (and has-datum (streamp datum)) datum nil)))
        (:package-error (simple 'zl-sys::simple-package-error :package (if has-datum datum nil)))
        (:stream-error (simple 'zl-sys::simple-stream-error :stream (if (and has-datum (streamp datum)) datum nil)))
        (:end-of-file
         (if (and has-datum (streamp datum))
             (make-condition 'end-of-file :stream datum)
             (simple 'zl-sys::simple-end-of-file :stream nil)))
        (:file-error (simple 'zl-sys::simple-file-error :pathname (if has-datum datum nil)))
        (:print-not-readable (make-condition 'print-not-readable :object (if has-datum datum nil)))
        (:storage-condition (simple 'zl-sys::simple-storage-condition))
        (:unimplemented (simple 'zilisp:unimplemented))
        ;; COMMON-LISP パッケージの未実装の関数・変数（Zig の callSignalHook が分ける）
        (:unimplemented-function
         (make-condition 'zilisp:unimplemented :format-control "関数 ~S は未実装です" :format-arguments (list datum)))
        (:unimplemented-variable
         (make-condition 'zilisp:unimplemented :format-control "変数 ~S は未実装です" :format-arguments (list datum)))
        (t (simple 'simple-error))))))

;;; 型の分岐と検査（CLHS 5.3・9.2）

(defun zl-sys::%case-failure (name datum expected-type possibilities)
  (error 'zl-sys::case-failure :name name :datum datum :expected-type expected-type :possibilities possibilities))

;; case の節のキーを並べる（ecase の報告に使う）
(defun zl-sys::%case-keys (clauses)
  (mapcan (lambda (c) (if (listp (car c)) (copy-list (car c)) (list (car c)))) clauses))

(defmacro ecase (keyform &rest clauses)
  (let ((v (gensym "KEY")) (keys (zl-sys::%case-keys clauses)))
    `(let ((,v ,keyform))
       (case ,v ,@clauses
         (otherwise (zl-sys::%case-failure 'ecase ,v '(member ,@keys) ',keys))))))

;; otherwise を「どれにも当たらない」節にするのは typecase だけ（otherwise-p）。etypecase・ctypecase では otherwise も
;; 型指定子として扱う（CLHS。SBCL 2.6.7 と同じ。Codex のレビュー P25 4回目 #4）。t は型として常に真なので同じ
(defun zl-sys::%typecase-clauses (v clauses &optional (otherwise-p t))
  (mapcar (lambda (c)
            (if (or (eq (car c) t) (and otherwise-p (eq (car c) 'otherwise)))
                `(t ,@(or (cdr c) '(nil)))
                `((typep ,v ',(car c)) ,@(or (cdr c) '(nil)))))
          clauses))

(defmacro typecase (keyform &rest clauses)
  (let ((v (gensym "KEY")))
    `(let ((,v ,keyform))
       (cond ,@(zl-sys::%typecase-clauses v clauses)))))

(defmacro etypecase (keyform &rest clauses)
  (let ((v (gensym "KEY")) (types (mapcar #'car clauses)))
    `(let ((,v ,keyform))
       (cond ,@(zl-sys::%typecase-clauses v clauses nil)
             (t (zl-sys::%case-failure 'etypecase ,v '(or ,@types) ',types))))))

;; 新しい値を読む（store-value の :interactive）
(defun zl-sys::%read-new-value ()
  (format *query-io* "~&Enter a form to be evaluated: ")
  (force-output *query-io*)
  (list (eval (read *query-io*))))

;; ccase・ctypecase：漏れたら store-value の restart で場所に新しい値を入れて、もう一度分岐する。
;; 場所の部分式（添字など）は、setf の展開で最初に1回だけ評価し、やり直しでも同じ場所を読み書きする。場所を読むのも最初の
;; 1回だけで、store-value の後は格納のフォームの値で分岐をやり直す。格納の変数が複数あれば、足りない値は NIL
;; （どれも SBCL 2.6.7 と同じ。Codex のレビュー P25 2回目 #3・3回目 #1・#2）
(defun zl-sys::%correctable-case (env keyplace dispatch)
  (destructuring-bind (temps vals stores store-form access) (zl-sys::%setf-expansion keyplace env)
    (let ((block (gensym "BLOCK")) (again (gensym "AGAIN")) (v (gensym "KEY")) (value (gensym "VALUE")))
      `(let* ,(zl-sys::%zip temps vals)
         (let ((,v ,access))
           (block ,block
             (tagbody
                ,again
                (return-from ,block
                  ,(funcall dispatch v
                            `(restart-case ,(funcall dispatch v nil)
                               (store-value (,value)
                                 :report (lambda (stream) (format stream "Supply a new value for ~S." ',keyplace))
                                 :interactive zl-sys::%read-new-value
                                 (setq ,v (multiple-value-bind ,stores (values ,value) ,store-form))
                                 (go ,again))))))))))))

(defmacro ccase (&environment env keyplace &rest clauses)
  (let ((keys (zl-sys::%case-keys clauses)))
    ;; dispatch：漏れたときのフォーム fallback が NIL なら、漏れの通知そのもの
    (zl-sys::%correctable-case
     env keyplace
     (lambda (v fallback)
       (if fallback
           `(case ,v ,@clauses (otherwise ,fallback))
           `(zl-sys::%case-failure 'ccase ,v '(member ,@keys) ',keys))))))

(defmacro ctypecase (&environment env keyplace &rest clauses)
  (let ((types (mapcar #'car clauses)))
    (zl-sys::%correctable-case
     env keyplace
     (lambda (v fallback)
       (if fallback
           `(cond ,@(zl-sys::%typecase-clauses v clauses nil) (t ,fallback))
           `(zl-sys::%case-failure 'ctypecase ,v '(or ,@types) ',types))))))

;; (check-type 場所 型 [型の説明])：型でなければ store-value の restart のある simple-type-error（SBCL と同じ文面）
(defun zl-sys::%check-type-error (place value type type-string)
  (restart-case
      (error 'simple-type-error
             :datum value :expected-type type
             :format-control (if type-string
                                 "The value of ~S is ~S, which is not ~A."
                                 "The value of ~S is ~S, which is not of type ~S.")
             :format-arguments (list place value (or type-string type)))
    (store-value (new-value)
      :report (lambda (stream) (format stream "Supply a new value for ~S." place))
      :interactive zl-sys::%read-new-value
      new-value)))

;; 場所は確かめるたびに1回読む（SBCL 2.6.7 と同じく、store-value の後は部分式を評価し直す。CLHS check-type）
(defmacro check-type (place type &optional type-string)
  (let ((v (gensym "VALUE")))
    `(do ((,v ,place ,place)) ((typep ,v ',type) nil)
       (setf ,place (zl-sys::%check-type-error ',place ,v ',type ,type-string)))))

;; (assert テスト [場所のリスト [指定子 引数 …]])：偽なら continue の restart のあるエラー（場所の値を尋ねることはしない）。
;; テストが関数の呼び出しなら、定数でない引数の値を報告に含める（SBCL 2.6.7 と同じ文面：failed with X = 3.）
(defun zl-sys::%assert-error (assertion values datum arguments)
  (restart-case
      (if datum
          (apply #'error datum arguments)
          (error 'simple-error
                 :format-control "The assertion ~S failed~:[.~:; with ~:*~{~S = ~S~^, ~}.~]"
                 :format-arguments (list assertion values)))
    (continue ()
      :report "Retry assertion."
      nil)))

(defun zl-sys::%constant-form-p (form)
  (or (keywordp form) (member form '(t nil)) (numberp form) (stringp form) (characterp form)
      (and (consp form) (eq (car form) 'quote))))

(defmacro assert (test-form &optional places datum &rest arguments)
  (declare (ignore places))
  ;; 引数を先に評価して表示するのは関数の呼び出しだけ。特殊演算子（if・let など）はそのまま評価する（Codex のレビュー P25 11回目）
  (if (and (consp test-form) (symbolp (car test-form)) (fboundp (car test-form)) (not (macro-function (car test-form)))
           (not (special-operator-p (car test-form))))
      (let* ((temps (mapcar (lambda (a) (declare (ignore a)) (gensym "ARG")) (cdr test-form)))
             (shown (mapcan (lambda (a temp) (if (zl-sys::%constant-form-p a) nil (list `',a temp)))
                            (cdr test-form) temps)))
        `(do () (nil)
           (let ,(mapcar #'list temps (cdr test-form))
             (if (,(car test-form) ,@temps) (return nil))
             (zl-sys::%assert-error ',test-form (list ,@shown) ,datum (list ,@arguments)))))
      `(do () (,test-form nil)
         (zl-sys::%assert-error ',test-form nil ,datum (list ,@arguments)))))

;;; ---------------------------------------------------------------------------
;;; 時刻（CLHS 25.1.4）。get-universal-time と、その土地の時刻との差（zl-sys::%timezone）は Zig（src/primitives/time.zig）。
;;; 引数の型と、範囲の外の年の扱いは SBCL 2.6.7 に合わせる

(defun zl-sys::%time-arg (value type)
  (unless (typep value type) (error 'type-error :datum value :expected-type type))
  value)

(defun zl-sys::%leap-year-p (year)
  (and (zerop (mod year 4)) (or (not (zerop (mod year 100))) (zerop (mod year 400)))))

;; 1900-01-01 から year 年の 1 月 1 日までの日数
(defun zl-sys::%days-before-year (year)
  (let ((y (1- year)))
    (+ (* 365 (- year 1900)) (- (+ (floor y 4) (floor y 400)) (floor y 100) 460))))

;; 1900-01-01 からの日数を、年・月・日にする
(defun zl-sys::%civil-from-days (days)
  (let ((year (+ 1900 (floor (* days 400) 146097))))
    (do () ((>= days (zl-sys::%days-before-year year))) (setq year (1- year)))
    (do () ((< days (zl-sys::%days-before-year (1+ year)))) (setq year (1+ year)))
    (let ((rest (- days (zl-sys::%days-before-year year)))
          (leap (zl-sys::%leap-year-p year))
          (month 1))
      (dolist (n '(31 28 31 30 31 30 31 31 30 31 30 31))
        (let ((len (if (and leap (= month 2)) 29 n)))
          (if (< rest len) (return))
          (setq rest (- rest len) month (1+ month))))
      (values year month (1+ rest)))))

;; year 年の 3 月 1 日 00:00:00 UTC の universal time
(defun zl-sys::%march-1 (year)
  (* 86400 (+ (zl-sys::%days-before-year year) 59 (if (zl-sys::%leap-year-p year) 1 0))))

;; universal time を、OS に渡す Unix の時刻にする。32 ビットの time_t の範囲の外は、その年の 3 月 1 日からの秒数を
;; 2035 年（後ろ）か 1903 年（前）の 3 月 1 日に足した時刻にする（どちらも次の年がうるう年。夏時間の規則は近い年のものを使う）
(defun zl-sys::%unix-range (universal-time)
  (let ((unix (- universal-time 2208988800)))
    (if (and (>= unix -2147483648) (< unix 2147483648))
        unix
        (multiple-value-bind (year month) (zl-sys::%civil-from-days (floor universal-time 86400))
          (let ((offset (- universal-time (zl-sys::%march-1 (if (>= month 3) year (1- year))))))
            (- (+ (zl-sys::%march-1 (if (minusp unix) 1903 2035)) offset) 2208988800))))))

;; その土地の時刻の UTC からの西向きの秒数（夏時間を含む）と、夏時間かどうか
(defun zl-sys::%seconds-west (universal-time)
  (zl-sys::%timezone (zl-sys::%unix-range universal-time)))

(defun decode-universal-time (universal-time &optional time-zone)
  (zl-sys::%time-arg universal-time 'unsigned-byte)
  (zl-sys::%time-arg time-zone '(or null (rational -24 24)))
  (let ((west 0) (daylight nil) (zone time-zone))
    ;; time-zone を指定したら夏時間は考えない（CLHS decode-universal-time）
    (if time-zone
        ;; 秒にした値は整数（SBCL 2.6.7 と同じ：1/7 や 1/7200 は type-error。Codex のレビュー P26 1回目 #4）
        (setq west (zl-sys::%time-arg (* time-zone 3600) 'fixnum))
        (multiple-value-bind (w d) (zl-sys::%seconds-west universal-time)
          (setq west w daylight d zone (if d (1+ (/ w 3600)) (/ w 3600)))))
    (multiple-value-bind (days secs) (floor (- universal-time west) 86400)
      (multiple-value-bind (year month date) (zl-sys::%civil-from-days days)
        (multiple-value-bind (hour r) (floor secs 3600)
          (multiple-value-bind (minute second) (floor r 60)
            ;; 1900-01-01 は月曜（曜日は 0 が月曜）
            (values second minute hour date month year (mod days 7) daylight zone)))))))

(defun get-decoded-time ()
  (decode-universal-time (get-universal-time)))

;; 2 桁の年は、今の年の前後 50 年の中の年にする（CLHS encode-universal-time）
(defun zl-sys::%pick-year (year)
  (let* ((current (nth-value 5 (get-decoded-time)))
         (guess (+ year (* (truncate (- current 50) 100) 100))))
    (if (> (- current guess) 50) (+ guess 100) guess)))

(defun encode-universal-time (second minute hour date month year &optional time-zone)
  (zl-sys::%time-arg second '(mod 60))
  (zl-sys::%time-arg minute '(mod 60))
  (zl-sys::%time-arg hour '(mod 24))
  (zl-sys::%time-arg date '(integer 1 31))
  (zl-sys::%time-arg month '(integer 1 12))
  (zl-sys::%time-arg year '(or (mod 100) (integer 1899)))
  (zl-sys::%time-arg time-zone '(or null (rational -24 24)))
  (let* ((year (if (< year 100) (zl-sys::%pick-year year) year))
         (days (+ (1- date)
                  (nth (1- month) '(0 31 59 90 120 151 181 212 243 273 304 334))
                  (if (and (> month 2) (zl-sys::%leap-year-p year)) 1 0)
                  (zl-sys::%days-before-year year)))
         (hours (+ hour (* days 24))))
    (zl-sys::%time-arg
     (if time-zone
         (+ second (* 60 (+ minute (* 60 (+ hours time-zone)))))
         ;; その土地の時刻：まず、その時刻を UTC とみなしたときの差で見当を付け、見当の時刻の差で直す
         (let* ((guess-west (zl-sys::%seconds-west (* hours 3600)))
                (guess (+ second (* 60 (+ minute (* hours 60))) guess-west)))
           (+ guess (- (zl-sys::%seconds-west guess) guess-west))))
     'unsigned-byte)))

;;; ---------------------------------------------------------------------------
;;; Phase 26：defstruct（CLHS defstruct。詳細設計 §10.5）
;;; 構造体は、クラスの記述とスロットの値を直接並べた 1 つのオブジェクト（Zig の zl-sys::%make-structure。
;;; src/primitives/structures.zig）。クラスの記述は simple-vector で、名前のシンボルの属性 zl-sys::%class に置く
;;; （condition と同じ場所。位置 0・1 は Zig の typep と印字が読む）：
;;;   #(名前 CPL :include の名前 スロット 標準の構築子の名前 印字の関数 読み取り用の構築子)
;;;   CPL は自身を含む上位の構造体の名前のリスト（最後は structure-object）、
;;;   スロットは (名前 initform 型 read-only アクセサの名前) のリスト（:include した構造体のスロットを先頭に含む。値の順）、
;;;   標準の構築子はキーワードの引数の構築子（#S の読み取りが呼ぶ。なければ NIL）、
;;;   印字の関数は (lambda (構造体 ストリーム) …) か NIL（NIL なら #S(…) の形）、
;;;   読み取り用の構築子は、標準の構築子と同じ引数でスロットの型を検査しない関数か NIL（型のあるスロットがなければ NIL。
;;;   reader が、#n= の仮の値を含む #S を読むときだけ使う）。
;;; (:type …)・:named・:initial-offset は未実装（zilisp:unimplemented）。print-object のメソッドは CLOS の Phase。

(setf (get 'structure-object 'zl-sys::%class) (vector 'structure-object '(structure-object) nil nil nil nil nil))

;; 構造体のクラスの記述。構造体の名前でなければ NIL
(defun zl-sys::%structure-class (name)
  (let ((class (zl-sys::%find-class name nil)))
    (if (and class (member 'structure-object (svref class 1))) class nil)))

;; 構造体を定義する（defstruct の展開先。コンパイル時にも実行する：後ろの defstruct の :include が読む）。
;; 印字の関数は :include した構造体のものを引き継ぐ（:print-function・:print-object があれば、後で置き換える）
(defun zl-sys::%define-structure (name include slots constructor)
  (let ((old (get name 'zl-sys::%class)))
    (when (or (get name 'zl-sys::%builtin-class)
              (and old (not (member 'structure-object (svref old 1)))))
      (error "Cannot change the kind of class ~S." name)))
  (let ((parent (if include (zl-sys::%structure-class include) nil)))
    (setf (get name 'zl-sys::%class)
          (vector name
                  (cons name (if parent (svref parent 1) '(structure-object)))
                  include slots constructor
                  (if parent (svref parent 5) nil)
                  nil))
    name))

(defun zl-sys::%set-structure-printer (name function)
  (setf (svref (zl-sys::%structure-class name) 5) function)
  (when (fboundp 'zl-sys::%register-structure-printer-method)
    (zl-sys::%register-structure-printer-method name))
  name)

(defun zl-sys::%set-structure-reader (name function)
  (setf (svref (zl-sys::%structure-class name) 6) function)
  name)

;; スロットの記述 → (名前 initform 型 read-only :type があったか :read-only があったか)
(defun zl-sys::%parse-structure-slot (spec)
  (cond ((symbolp spec) (list spec nil t nil nil nil))
        ((and (consp spec) (symbolp (car spec)) (listp (cdr spec)))
         (let ((type t) (read-only nil) (type-p nil) (read-only-p nil))
           (do ((o (cddr spec) (cddr o)))
               ((null o))
             (cond ((not (and (consp o) (consp (cdr o))))
                    (zl-sys::%macro-form-error "DEFSTRUCT のスロットのオプションが正しくありません" spec))
                   ((eq (car o) :type) (setq type (cadr o) type-p t))
                   ((eq (car o) :read-only) (setq read-only (if (cadr o) t nil) read-only-p t))
                   (t (zl-sys::%macro-form-error "DEFSTRUCT のスロットのオプションが正しくありません" spec))))
           (list (car spec) (cadr spec) type read-only type-p read-only-p)))
        (t (zl-sys::%macro-form-error "DEFSTRUCT のスロットの記述が正しくありません" spec))))

;; スロットのリストの中の、名前（文字列として同じ）のスロット
(defun zl-sys::%find-structure-slot (name slots)
  (dolist (s slots nil)
    (if (string= (symbol-name (car s)) (symbol-name name)) (return s))))

(defun zl-sys::%slot-keyword (name)
  (intern (symbol-name name) "KEYWORD"))

;; 値の式に、スロットの型の検査を付ける
(defun zl-sys::%checked-slot-form (form type)
  (if (eq type t) form `(zl-sys::%check-slot-type ,form ',type)))

;; キーワードの引数の構築子。引数の変数は gensym（initform はスロットの名前の変数を見ない。CLHS defstruct）
(defun zl-sys::%structure-keyword-constructor (constructor name slots)
  (let ((vars (mapcar (lambda (s) (gensym (symbol-name (car s)))) slots)))
    `(defun ,constructor (&key ,@(mapcar (lambda (s v) `((,(zl-sys::%slot-keyword (car s)) ,v) ,(cadr s))) slots vars))
       (zl-sys::%make-structure ',name ,@(mapcar (lambda (s v) (zl-sys::%checked-slot-form v (caddr s))) slots vars)))))

;; 読み取り用の構築子：標準の構築子と同じ引数と initform で、スロットの型を検査しない。reader が、スロットの値の中に
;; #n= の仮の値がある #S を読むときに呼び、仮の値が置き換わった後で zl-sys::%check-structure-slots が型を確かめる。
;; 検査を省略するのはこの構造体のスロットだけで、initform の中の別の構築子・setf はいつもどおり検査する
;; （スレッド全体で検査を止めると、そこから漏れる。Codex のレビュー P26 3回目 #1・4回目）
(defun zl-sys::%structure-reader-constructor (name slots)
  (let ((vars (mapcar (lambda (s) (gensym (symbol-name (car s)))) slots)))
    `(lambda (&key ,@(mapcar (lambda (s v) `((,(zl-sys::%slot-keyword (car s)) ,v) ,(cadr s))) slots vars))
       (zl-sys::%make-structure ',name ,@vars))))

;; 引数の並びを指定した構築子（BOA。CLHS 3.4.6）：既定値のない &optional・&key の変数はスロットの initform を既定値にし、
;; 並びにないスロットは initform の値にする
(defun zl-sys::%structure-boa-constructor (constructor name slots lambda-list)
  (let ((state :required) (new nil) (bound nil))
    (dolist (item lambda-list)
      (cond ((member item '(&optional &rest &key &aux &allow-other-keys))
             (unless (eq item '&allow-other-keys) (setq state item))
             (push item new))
            ((member state '(:required &rest))
             (push item bound)
             (push item new))
            (t
             ;; &optional・&key・&aux：変数、(変数)、(変数 既定値 …)、((キーワード 変数) …)
             (let* ((head (if (consp item) (car item) item))
                    (var (if (consp head) (cadr head) head))
                    (slot (zl-sys::%find-structure-slot var slots)))
               (push var bound)
               ;; supplied-p の変数も、同じ名前のスロットの値になる（Codex のレビュー P26 1回目 #2）
               (if (and (consp item) (consp (cdr item)) (consp (cddr item)) (not (eq state '&aux)))
                   (push (caddr item) bound))
               (push (cond ((and (consp item) (consp (cdr item))) item)
                           ((and slot (not (eq state '&aux))) (list head (cadr slot)))
                           (t item))
                     new)))))
    `(defun ,constructor ,(reverse new)
       (zl-sys::%make-structure
        ',name
        ,@(mapcar (lambda (s)
                    (let ((var (dolist (b bound nil)
                                 (if (string= (symbol-name b) (symbol-name (car s))) (return b)))))
                      (zl-sys::%checked-slot-form (if var var (cadr s)) (caddr s))))
                  slots)))))

(defun zl-sys::%expand-defstruct (name-and-options slot-descriptions)
  (let* ((name (if (consp name-and-options) (car name-and-options) name-and-options))
         (doc (and (stringp (car slot-descriptions)) (car slot-descriptions)))
         (options (if (consp name-and-options) (cdr name-and-options) nil))
         (conc-name nil) (conc-name-p nil)
         (constructors nil) (constructor-p nil)
         (copier nil) (copier-p nil)
         (predicate nil) (predicate-p nil)
         (include nil) (overrides nil) (overridden nil)
         (printer nil) (printer-p nil)
         (slots nil) (forms nil))
    (unless (and name (symbolp name))
      (zl-sys::%macro-form-error "DEFSTRUCT の名前が正しくありません" name-and-options))
    (setq conc-name (concatenate 'string (symbol-name name) "-"))
    (dolist (option options)
      (let ((key (if (consp option) (car option) option))
            (args (if (consp option) (cdr option) nil)))
        ;; 引数の個数・型と、同じオプションの重なり（SBCL 2.6.7 もエラー。:constructor は重ねてよい。
        ;; Codex のレビュー P26 1回目 #5）
        (when (or (not (listp args))
                  (and (member key '(:conc-name :copier :predicate :print-function :print-object)) (cdr args))
                  (and (eq key :constructor) (cddr args))
                  (and (eq key :conc-name) conc-name-p)
                  (and (eq key :copier) copier-p)
                  (and (eq key :predicate) predicate-p))
          (zl-sys::%macro-form-error "DEFSTRUCT のオプションの引数が多すぎるか、同じオプションが重なっています" option))
        (when (and (member key '(:copier :predicate)) args (not (symbolp (car args))))
          (error 'type-error :datum (car args) :expected-type 'symbol))
        (cond ((eq key :conc-name)
               (setq conc-name-p t
                     ;; NIL（引数なしも）は接頭辞なしで、アクセサはスロットのシンボルそのもの。空の文字列は、名前を今の
                     ;; パッケージに intern する（SBCL 2.6.7 と同じ。Codex のレビュー P26 2回目 #4）
                     conc-name (if (and args (car args)) (string (car args)) nil)))
              ((eq key :constructor)
               (setq constructor-p t)
               (cond ((null args) (push (list (intern (concatenate 'string "MAKE-" (symbol-name name)))) constructors))
                     ((null (car args)))
                     (t (push args constructors))))
              ((eq key :copier)
               (setq copier-p t
                     copier (if args (car args) (intern (concatenate 'string "COPY-" (symbol-name name))))))
              ((eq key :predicate)
               (setq predicate-p t
                     predicate (if args (car args) (intern (concatenate 'string (symbol-name name) "-P")))))
              ((eq key :include)
               (when (or include (null args))
                 (zl-sys::%macro-form-error "DEFSTRUCT の :include が正しくありません" option))
               (setq include (car args) overrides (cdr args)))
              ((member key '(:print-function :print-object))
               (when printer-p
                 (zl-sys::%macro-form-error "DEFSTRUCT の印字の関数の指定は 1 つだけです" option))
               (setq printer-p t)
               ;; 引数なしと NIL は #S(…) の形に戻す（:include で引き継いだ印字の関数も外す。Codex のレビュー P26 2回目 #5）
               (when (and args (car args))
                 ;; 関数は呼ぶときに探す（後から defun した関数でもよい。define-condition の :report と同じ）
                 (let ((f (car args)) (o (gensym "OBJECT")) (s (gensym "STREAM")))
                   (setq printer
                         (if (eq key :print-function)
                             `(lambda (,o ,s) (funcall (function ,f) ,o ,s (zl-sys::%print-depth)))
                             `(lambda (,o ,s) (funcall (function ,f) ,o ,s)))))))
              ((member key '(:type :named :initial-offset))
               (zl-sys::%unimplemented-error "DEFSTRUCT の :type・:named・:initial-offset は未実装です" option))
              (t (zl-sys::%macro-form-error "DEFSTRUCT のオプションが正しくありません" option)))))
    (unless constructor-p
      (push (list (intern (concatenate 'string "MAKE-" (symbol-name name)))) constructors))
    (unless copier-p (setq copier (intern (concatenate 'string "COPY-" (symbol-name name)))))
    (unless predicate-p (setq predicate (intern (concatenate 'string (symbol-name name) "-P"))))
    (setq constructors (reverse constructors))
    ;; :include した構造体のスロット（既定値・型・read-only は書き換えられる）
    (when include
      (let ((parent (zl-sys::%structure-class include)))
        (unless parent
          (zl-sys::%macro-form-error "DEFSTRUCT の :include の構造体が定義されていません" include))
        (setq slots (mapcar #'copy-list (svref parent 3)))
        (dolist (spec overrides)
          (let* ((o (zl-sys::%parse-structure-slot spec))
                 (s (zl-sys::%find-structure-slot (car o) slots)))
            (unless s
              (zl-sys::%macro-form-error "DEFSTRUCT の :include のスロットが、元の構造体にありません" spec))
            ;; 同じスロットを 2 回は書き換えられない（Codex のレビュー P26 2回目 #6）
            (when (member s overridden)
              (zl-sys::%macro-form-error "DEFSTRUCT の :include で、同じスロットを 2 回書き換えています" spec))
            (push s overridden)
            ;; 初期値は、書いてあるときだけ書き換える：(x) と x は元の初期値のまま、(x nil) は NIL
            ;; （SBCL 2.6.7 と同じ。Codex のレビュー P26 2回目 #2）
            (if (and (consp spec) (consp (cdr spec))) (setf (cadr s) (cadr o)))
            ;; 型を書き換えても、元の構造体の型は満たさなければならない（元のアクセサからも読むので）：両方の型にする
            ;; （SBCL 2.6.7 も両方で検査する。Codex のレビュー P26 1回目 #3）
            (if (nth 4 o)
                (setf (caddr s) (cond ((eq (caddr s) t) (caddr o))
                                      ((or (eq (caddr o) t) (equal (caddr o) (caddr s))) (caddr s))
                                      (t (list 'and (caddr s) (caddr o))))))
            (if (nth 5 o)
                (if (and (nth 3 s) (not (nth 3 o)))
                    (zl-sys::%macro-form-error "DEFSTRUCT の :include で、read-only のスロットを書き換えられるようにはできません" spec)
                    (setf (nth 3 s) (nth 3 o))))))))
    ;; 文書の文字列
    (if (stringp (car slot-descriptions)) (setq slot-descriptions (cdr slot-descriptions)))
    (let ((inherited (length slots)) (index 0) (own nil))
      (dolist (spec slot-descriptions)
        (let ((s (zl-sys::%parse-structure-slot spec)))
          (when (or (zl-sys::%find-structure-slot (car s) slots) (zl-sys::%find-structure-slot (car s) own))
            (zl-sys::%macro-form-error "DEFSTRUCT のスロットの名前が重なっています" spec))
          (push (list (car s) (cadr s) (caddr s) (nth 3 s) nil) own)))
      (setq slots (append slots (reverse own)))
      ;; アクセサ。:include した構造体のアクセサと同じ名前になるものは、定義し直さない（元のアクセサがそのまま使える）
      (dolist (s slots)
        (let ((accessor (if (null conc-name)
                            (car s)
                            (intern (concatenate 'string conc-name (symbol-name (car s)))))))
          (unless (and (< index inherited) (eq accessor (nth 4 s)))
            (push `(defun ,accessor (object) (zl-sys::%structure-ref object ',name ,index)) forms)
            (unless (nth 3 s)
              (push `(defun (setf ,accessor) (value object)
                       (zl-sys::%structure-set object ',name ,index ,(zl-sys::%checked-slot-form 'value (caddr s))))
                    forms)))
          (setf (nth 4 s) accessor)
          (setq index (1+ index)))))
    (dolist (c constructors)
      (push (if (cdr c)
                (zl-sys::%structure-boa-constructor (car c) name slots (cadr c))
                (zl-sys::%structure-keyword-constructor (car c) name slots))
            forms))
    (when copier
      (push `(defun ,copier (object)
               (if (zl-sys::%structure-p object ',name)
                   (copy-structure object)
                   (error 'type-error :datum object :expected-type ',name)))
            forms))
    (when predicate
      (push `(defun ,predicate (object) (zl-sys::%structure-p object ',name)) forms))
    `(progn
       (eval-when (:compile-toplevel :load-toplevel :execute)
         (zl-sys::%define-structure ',name ',include ',slots
                                    ',(dolist (c constructors nil) (if (null (cdr c)) (return (car c))))))
       ,@(when doc `((zl-sys::%save-doc ',name 'type ,doc)))
       ,@(if printer-p `((zl-sys::%set-structure-printer ',name ,printer)) nil)
       ;; 標準の構築子があり、型のあるスロットがあれば、読み取り用の構築子も置く
       ,@(if (and (dolist (c constructors nil) (if (null (cdr c)) (return t)))
                  (dolist (s slots nil) (unless (eq (caddr s) t) (return t))))
             `((zl-sys::%set-structure-reader ',name ,(zl-sys::%structure-reader-constructor name slots)))
             nil)
       ,@(reverse forms)
       ',name)))

(defmacro defstruct (name-and-options &rest slot-descriptions)
  (zl-sys::%expand-defstruct name-and-options slot-descriptions))

;;; 印字（SBCL 2.6.7 の default-structure-print と同じ形：#S(名前 :スロット 値 …)）

(defun zl-sys::%print-structure-slot (object name slot index stream)
  ;; スロットの名前は、いつもキーワードとして : を付けて書く（SBCL の output-symbol）
  (write (zl-sys::%slot-keyword (car slot)) :stream stream :escape t)
  (write-char #\Space stream)
  (if *print-pretty* (pprint-newline :miser stream))
  (write (zl-sys::%structure-ref object name index) :stream stream))

(defun zl-sys::%default-structure-print (object stream class)
  (let ((name (svref class 0)) (slots (svref class 3)))
    (cond ((null slots)
           ;; スロットのない構造体は、*print-level* の深さに数えない
           (write-string "#S(" stream)
           (prin1 name stream)
           (write-char #\) stream))
          (*print-pretty*
           (pprint-logical-block (stream nil :prefix "#S(" :suffix ")")
             (write name :stream stream)
             (write-char #\Space stream)
             (pprint-newline :linear stream)
             (do ((index 0 (1+ index)) (remaining slots (cdr remaining)))
                 (nil)
               (pprint-pop)
               (zl-sys::%print-structure-slot object name (car remaining) index stream)
               (if (null (cdr remaining)) (return nil))
               (write-char #\Space stream)
               (pprint-newline :linear stream))))
          ((and *print-level* (not *print-readably*) (>= (zl-sys::%print-depth) *print-level*))
           (write-char #\# stream))
          (t
           (zl-sys::%print-descend
            (lambda ()
              (write-string "#S(" stream)
              (write name :stream stream)
              (do ((index 0 (1+ index)) (remaining slots (cdr remaining))
                   (limit (if (and *print-length* (not *print-readably*)) *print-length* nil)))
                  ((or (null remaining) (and limit (>= index limit)))
                   (write-string (if remaining " ...)" ")") stream))
                (write-char #\Space stream)
                (zl-sys::%print-structure-slot object name (car remaining) index stream))))))))

(defun zl-sys::%print-structure (object stream)
  (let* ((class (zl-sys::%structure-class-of object))
         (printer (svref class 5)))
    (if printer
        (funcall printer object stream)
        (zl-sys::%default-structure-print object stream class))
    object))

;; 構造体のスロットの型を確かめる。reader が、読み取り用の構築子（型を検査しない）で作った構造体に対して、中の #n# の
;; 仮の値がすべて置き換わった後で呼ぶ：#1=#S(node :next #1#)（src/reader/value_builder.zig の labelFinish。
;; Codex のレビュー P26 1回目 #1）
(defun zl-sys::%check-structure-slots (object)
  (let ((class (zl-sys::%structure-class-of object)) (index 0))
    (dolist (s (svref class 3) object)
      (zl-sys::%check-slot-type (zl-sys::%structure-ref object (svref class 0) index) (caddr s))
      (setq index (1+ index)))))

;;; #S(名前 スロット 値 …) の読み取り（src/reader/value_builder.zig の structure が呼ぶ）。標準の構築子を呼ぶ。
;;; pending が真（値の中に #n= の仮の値がある）で、読み取り用の構築子があれば、そちらを呼ぶ。
;;; 形の誤りは数を返す（reader-error にするのは Zig の側）：1 リストでない・名前がない、2 構造体がない、3 構築子がない、
;;; 4 スロットと値の並びの誤り、5 構築子がまだ定義されていない
(defun zl-sys::%read-structure (form pending)
  (if (not (and (consp form) (car form) (symbolp (car form))))
      1
      (let ((class (zl-sys::%structure-class (car form))) (args nil))
        (cond ((null class) 2)
              ((null (svref class 4)) 3)
              ;; コンパイル時には構造体の定義だけがあり、構築子はまだない（構造体のリテラルは実行時にだけ読める）
              ((not (fboundp (svref class 4))) 5)
              (t (do ((x (cdr form) (cddr x)))
                     ((null x) (apply (if (and pending (svref class 6)) (svref class 6) (svref class 4)) (nreverse args)))
                   (if (or (not (consp x)) (not (consp (cdr x)))
                           (not (or (symbolp (car x)) (stringp (car x)) (characterp (car x)))))
                       (return 4))
                   (push (intern (string (car x)) "KEYWORD") args)
                   (push (cadr x) args)))))))

;;; 大域宣言。型・最適化の指定は DECLARE と同様にコード生成には使わない。
(define-condition zl-sys::arg-count-error (program-error) ())
(define-condition zl-sys::simple-style-warning (simple-condition style-warning) ())

(defun zl-sys::%check-optimize (qualities)
  (let ((seen nil))
    (dolist (q qualities)
      (let ((name (if (consp q) (car q) q))
            (level (cond ((atom q) 3)
                         ((and (consp (cdr q)) (null (cddr q))) (cadr q)))))
        (cond ((not (and (member name '(speed space safety debug compilation-speed))
                         (integerp level) (<= 0 level 3)))
               (warn "OPTIMIZE の指定が正しくありません: ~S" q))
              ((and (assoc name seen) (/= (cdr (assoc name seen)) level))
               (warn 'zl-sys::simple-style-warning
                     :format-control "OPTIMIZE の指定が重複しています: ~S"
                     :format-arguments (list name)))
              (t (push (cons name level) seen)))))))

;; 未定義の型名も前方参照できる。既知の型は外側の形だけを調べる。
(defun zl-sys::%check-proclaimed-type (type functionp)
  (let ((head (if (consp type) (car type) type)))
    (unless (and (symbolp head) (or (not functionp) (eq head 'function)))
      (error "型指定が正しくありません: ~S" type))
    (when (consp type)
      (let ((args (cdr type)))
        (when (and (member head '(function integer rational real float single-float double-float
                                  short-float long-float cons vector array simple-array))
                   (> (length args) 2))
          (error 'zl-sys::arg-count-error))
        (cond ((eq head 'function)
               (unless (or (eq (car args) '*) (listp (car args)))
                 (zl-sys::%type-error (car args) '(or list (eql *)))))
              ((and (member head '(integer rational real float single-float double-float
                                   short-float long-float signed-byte unsigned-byte mod))
                    (not (zl-sys::%valid-type-shape-p type)))
               (error "型指定が正しくありません: ~S" type)))))))

(defun zl-sys::%proclaim (spec)
  (unless spec (error 'zl-sys::arg-count-error))
  (let ((id (car spec)) (args (cdr spec)))
    (cond
      ((eq id 'optimize) (zl-sys::%check-optimize args))
      ((member id '(special declaration))
       (dolist (name args args)
         (unless (symbolp name) (error "宣言にはシンボルが必要です: ~S" name))
         (if (eq id 'special)
             (zl-sys::%proclaim-special name t)
             (progn
               (when (eq (symbol-package name) (find-package :cl))
                 (error 'zl-sys::simple-package-error :package (symbol-package name)
                        :format-control "COMMON-LISP の名前は宣言名にできません: ~S"
                        :format-arguments (list name)))
               (setf (get name 'zl-sys::%declaration) t)))))
      ((member id '(inline notinline))
       (dolist (name args)
         (cond ((symbolp name) (zl-sys::%proclaim-inline name (eq id 'notinline)))
               ((and (consp name) (eq (car name) 'setf) (symbolp (second name)))
                (setf (get (second name) 'zl-sys::%setf-notinline) (eq id 'notinline)))
               ((not (consp name)) (error "関数名が正しくありません: ~S" name)))))
      ((member id '(ignore ignorable dynamic-extent)) nil)
      ((and (symbolp id) (get id 'zl-sys::%declaration)) nil)
      ((or (member id '(type ftype)) (zl-sys::%declaration-type-p id))
       (let* ((explicit (member id '(type ftype)))
              (type (if explicit (car args) id))
              (names (if explicit (cdr args) args)))
         (when (and explicit (null args)) (error 'zl-sys::arg-count-error))
         (zl-sys::%check-proclaimed-type type (eq id 'ftype))
         (dolist (name names names)
           (unless (or (symbolp name)
                       (and (eq id 'ftype) (consp name) (eq (car name) 'setf)
                            (consp (cdr name)) (symbolp (cadr name)) (null (cddr name))))
             (error "宣言の名前が正しくありません: ~S" name)))))
      (t (warn "未知の宣言です: ~S" spec) (values)))))

(defun proclaim (spec)
  (zl-sys::%proclaim spec)
  (values))

(defmacro declaim (&rest specs)
  `(eval-when (:compile-toplevel :load-toplevel :execute)
     ,@(mapcar (lambda (spec) `(zl-sys::%proclaim ',spec)) specs)))

(defun zl-sys::%compiled-error (report)
  (error 'zl-sys::compiled-program-error
         :format-control "~A" :format-arguments (list report)))

;; 検査のために主値だけを取り出しても、返すときは元の個数を保つ。
(defun zl-sys::%the (type results)
  (flet ((check (value spec)
           (unless (typep value spec) (zl-sys::%type-error value spec))))
    (if (and (consp type) (eq (car type) 'values))
        (let ((types (cdr type)) (tail results) (optional nil))
          (loop while types do
            (let ((spec (pop types)))
              (cond ((eq spec '&optional) (setq optional t))
                    ((eq spec '&rest)
                     (dolist (v tail) (check v (car types)))
                     (setq types nil tail nil))
                    ((or tail (not optional)) (check (pop tail) spec)))))
          (when (and optional tail) (zl-sys::%type-error results type)))
        (check (car results) type)))
  (values-list results))

(define-setf-expander the (&environment env type place)
  (multiple-value-bind (temps vals stores writer reader) (get-setf-expansion place env)
    (values temps vals stores
            `(progn (the ,type (values ,@stores)) ,writer)
            `(the ,type ,reader))))

(defun zl-sys::%symbol-expander (expansion)
  (lambda (form env) (declare (ignore form env)) expansion))

(defmacro define-symbol-macro (name expansion)
  `(eval-when (:compile-toplevel :load-toplevel :execute)
     (zl-sys::%symbol-macro ',name ',expansion)))

(defun (setf macro-function) (function name &optional env)
  (zl-sys::%set-macro function name env))

(defmacro define-compiler-macro (name lambda-list &body body)
  `(zl-sys::%compiler-macro-definition ,name ,lambda-list ,@body))

(defun compiler-macro-function (name &optional env)
  (declare (ignore env))
  (if (symbolp name) (get name 'zl-sys::%compiler-macro)
      (get (second name) 'zl-sys::%setf-compiler-macro)))

(defun (setf compiler-macro-function) (function name &optional env)
  (declare (ignore env))
  (unless (or (null function) (functionp function))
    (error 'type-error :datum function :expected-type '(or null function)))
  (if (symbolp name) (setf (get name 'zl-sys::%compiler-macro) function)
      (setf (get (second name) 'zl-sys::%setf-compiler-macro) function)))

(defun zl-sys::%define-compiler-macro (name function lambda-list)
  (declare (ignore lambda-list))
  (setf (compiler-macro-function name) function)
  name)

;; (byte 幅 位置) が直接書かれていれば、対を作らず幅と位置を渡す。
;; 位置まで評価したところで検査し、エラー時に後続のフォームを実行しない。
(defun zl-sys::%inline-byte-p (spec)
  (and (consp spec) (eq (car spec) 'byte)
       (consp (cdr spec)) (consp (cddr spec)) (null (cdddr spec))))

(defun zl-sys::%field-call (form args op write)
  (let ((spec (if write (second args) (first args))))
    (if (and (= (length args) (if write 3 2)) (zl-sys::%inline-byte-p spec))
        (let ((size (gensym)) (new (gensym)))
          `(let* (,@(when write `((,new ,(first args)))) (,size ,(second spec)))
             (,op ,@(when write (list new)) ,size
                  (zl-sys::%check-byte ,size ,(third spec)) ,(car (last args)))))
        form)))

(define-compiler-macro ldb (&whole form &rest args)
  (zl-sys::%field-call form args 'zl-sys::%ldb nil))
(define-compiler-macro ldb-test (&whole form &rest args)
  (zl-sys::%field-call form args 'zl-sys::%ldb-test nil))
(define-compiler-macro mask-field (&whole form &rest args)
  (zl-sys::%field-call form args 'zl-sys::%mask-field nil))
(define-compiler-macro dpb (&whole form &rest args)
  (zl-sys::%field-call form args 'zl-sys::%dpb t))
(define-compiler-macro deposit-field (&whole form &rest args)
  (zl-sys::%field-call form args 'zl-sys::%deposit-field t))

(defun zl-sys::%field-place (op update spec place env)
  (destructuring-bind (temps vals stores writer reader) (zl-sys::%setf-expansion place env)
    (let* ((inline (zl-sys::%inline-byte-p spec))
           (a (gensym)) (b (gensym)) (store (gensym))
           (arg (if inline `(byte ,a ,b) a)))
      (list (append (if inline (list a b) (list a)) temps)
            (append (if inline (list (second spec) `(zl-sys::%check-byte ,a ,(third spec)))
                        (list spec)) vals)
            (list store)
            (zl-sys::%bind-stores nil nil stores `(,update ,store ,arg ,reader)
                                  (list writer store))
            `(,op ,arg ,reader)))))

(define-setf-expander ldb (&environment env spec place)
  (values-list (zl-sys::%field-place 'ldb 'dpb spec place env)))
(define-setf-expander mask-field (&environment env spec place)
  (values-list (zl-sys::%field-place 'mask-field 'deposit-field spec place env)))

(defun compile (name &optional (definition (fdefinition name)))
  (let ((fn (if (functionp definition) definition (eval (list 'function definition)))))
    (when name (setf (fdefinition name) fn))
    (values (or name fn) nil nil)))

(defun zl-sys::%modify-expansion (place env function args)
  (destructuring-bind (temps vals stores writer reader) (zl-sys::%setf-expansion place env)
    (zl-sys::%bind-stores temps vals stores (list* function reader args) (list writer))))

(defmacro define-modify-macro (name lambda-list function &optional doc)
  (let ((env (gensym)) (place (gensym)) (args nil) (rest nil))
    (do ((ll lambda-list (cdr ll))) ((null ll))
      (cond ((eq (car ll) '&rest) (setq rest (second ll)) (return))
            ((not (eq (car ll) '&optional))
             (push (if (consp (car ll)) (caar ll) (car ll)) args))))
    `(defmacro ,name (&environment ,env ,place ,@lambda-list)
       ,@(when doc (list doc))
       (zl-sys::%modify-expansion ,place ,env ',function (list* ,@(reverse args) ,rest)))))
