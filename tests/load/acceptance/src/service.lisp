(in-package :acceptance)

;; 子は指定された環境変数の値に区切りの | を付けて出力する。
(defun make-request (digits)
  (let* ((key "ZILISP_ACCEPTANCE_DIGITS")
         (saved (zilisp:getenv key)))
    (unwind-protect
         (progn
           (setf (zilisp:getenv key) digits)
           (assert (equal digits (zilisp:getenv key)))
           (multiple-value-bind (status output)
               (zilisp:run-program
                #+windows "zig-out/ffi/zilisp_os_child.exe"
                #-windows "zig-out/ffi/zilisp_os_child"
                (list "env" key) :output :string)
             (assert (zerop status))
             output))
      (setf (zilisp:getenv key) saved))))

;; 要求は改行なし。区切りの後の EOF まで読んでから応答する。
(defun receive-digits (server)
  (multiple-value-bind (request eof) (read-line server)
    (assert eof)
    (let ((end (1- (length request))))
      (assert (and (plusp end) (char= #\| (char request end))))
      (subseq request 0 end))))

(defun serve (server transform)
  (let ((digits (receive-digits server)))
    (multiple-value-bind (sum bounds release)
        (process-digits digits transform)
      (format server "~d ~d~%" (length digits) sum)
      (finish-output server)
      (values bounds release))))

(defun transact (client server request transform)
  (write-string request client)
  (zilisp:tcp-shutdown-output client)
  (multiple-value-bind (bounds release) (serve server transform)
    (values (read-line client) bounds release)))

(defun run (digits transform)
  (let ((request (make-request digits)))
    (with-open-stream (listener (zilisp:tcp-listen 0 :host "127.0.0.1"))
      (let ((port (zilisp:tcp-local-port listener)))
        (with-open-stream (client (zilisp:tcp-connect "127.0.0.1" port :timeout 60))
          (with-open-stream (server (zilisp:tcp-accept listener :timeout 60))
            (multiple-value-bind (reply bounds release)
                (transact client server request transform)
              (values request reply bounds release))))))))
