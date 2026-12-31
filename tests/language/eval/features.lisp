;; 機能式の読み取りでは、動的束縛とパッケージの違いを反映する。
(defun show-feature (value)
  (write-line (prin1-to-string value)))

(show-feature (list (not (null (member :common-lisp *features*)))
                    (not (null (member :zilisp *features*)))
                    (member :asdf *features*)))
(let ((*features* (list :x 'cl-user::y :|small|)))
  (show-feature (read-from-string "(#+x a #+y b #+cl-user::y c #+cl-user::x d #+|small| e #+small f #+#:x g)"))
  (show-feature (read-from-string "(#+(and x (not y)) a #-(:or :x y) b #+(cl:and (or) x) c #+(and) d #-common-lisp e)"))
  (show-feature (read-from-string "(#+x a #.(pushnew :y *features*) #+y b)"))
  (show-feature (handler-case (read-from-string "#+(#:and x) a b") (error () :error)))
  (show-feature (handler-case (read-from-string "#+no-such-package::x a b") (error () :error)))
  (show-feature (eq *package* (find-package :cl-user))))
(show-feature (handler-case (progv '(*features*) '(42) (read-from-string "#+x a b"))
                (type-error () :type-error)))

;; VM では直前の pushnew が効き、ネイティブではコンパイル時の変更だけが読み取りに効く。
(pushnew :feature-runtime *features*)
(eval-when (:compile-toplevel) (pushnew :feature-compiler *features*))
#-feature-runtime (eval-when (:execute) (error "VM did not see runtime feature"))
#+feature-runtime (eval-when (:load-toplevel) (error "Compiler saw runtime feature"))
#-feature-compiler (eval-when (:load-toplevel) (error "Compiler missed compile-time feature"))
(show-feature (read-from-string "(#+feature-runtime runtime #+feature-compiler compiler)"))
