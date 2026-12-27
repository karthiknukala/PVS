;;; Load in the existing PVS listener. Keep the workspace and Lisp process.
(in-package :pvs-jsonrpc)

(defparameter *pim-methods-file*
  (merge-pathnames "json/pvs-json-methods-patch.lisp" *load-truename*))

;; WebSocket callbacks run in Hunchentoot workers. Their console chatter
;; would overwrite the ILISP prompt, causing the next normal PVS command to
;; interrupt Lisp. Bind only the listener's worker tree, never the REPL.
(defun pim-listener-bindings ()
  '((*standard-output* . (make-broadcast-stream))
    (*trace-output* . (make-broadcast-stream))
    (bt:*default-special-bindings* . (pim-listener-bindings))))

(defun pim-start-listener (port)
  ;; Recent Clack spawns its initial thread via BT2, then Hunchentoot
  ;; spawns its accept and connection threads via the original BT API.
  (let* ((bt:*default-special-bindings* (append (pim-listener-bindings)
                                                bt:*default-special-bindings*))
         (bindings (and (find-package :bt2)
                        (find-symbol "*DEFAULT-SPECIAL-BINDINGS*" :bt2))))
    (progv (when bindings (list bindings))
           (when bindings (list (append (pim-listener-bindings)
                                        (symbol-value bindings))))
      (pvs-ws:start-pvs-server :port port :max-attempts 0))))

(defun pim-load-methods ()
  ;; DEFREQUEST replaces entries in this special variable. Publish the
  ;; updated list only after loading finishes, so connected clients always
  ;; see a complete registry.
  (setf *pvs-request-methods*
        (let ((*pvs-request-methods* *pvs-request-methods*))
          (load *pim-methods-file* :print nil :verbose nil)
          *pvs-request-methods*))
  (length *pvs-request-methods*))

(defun pim-restart-listener (port)
  (check-type port (integer 1 65535))
  (when (or pvs::*in-checker* pvs::*in-evaluator*
            (some #'pvs::session-alive-p pvs::*all-sessions*))
    (error "Finish active PVS proofs and evaluator sessions before restarting"))
  ;; Load first. A load error must not take a working listener offline.
  (pim-load-methods)
  (pvs-ws:stop-pvs-server)
  (setf pvs-ws::*websocket-server* nil)
  ;; Clack returns a handler thread on some builds. Choose the port here
  ;; and disable automatic port increments so we can return the exact port.
  (loop for candidate from port to (min 65535 (+ port 100))
        when (eq (pvs-ws::port-availability-status "127.0.0.1" candidate)
                 :available)
          return (progn
                   (pim-start-listener candidate)
                   candidate)
        finally (error "No loopback port available starting at ~d" port)))

