;; QUIT は UNIX-STATUS を実際の終了コードとして返し、既定では cleanup を通る。
(unwind-protect (quit :unix-status 37) (write-line "cleanup"))
(write-line "continued")
