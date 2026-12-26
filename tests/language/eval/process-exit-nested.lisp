;; EXIT による cleanup の途中の EXIT は :abort t 相当。外側の cleanup を通らない。
(unwind-protect
     (unwind-protect (exit :code 9)
       (write-line "inner")
       (finish-output)
       (exit))
  (write-line "outer")
  (finish-output))
