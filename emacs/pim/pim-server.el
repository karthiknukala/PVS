;;; pim-server.el --- Start PVS or attach to an existing server -*- lexical-binding: t; -*-

(require 'pim-proof)

(defcustom pim-pvs-program
  (let ((local (expand-file-name "../../pvs" (file-name-directory
                                              (or load-file-name buffer-file-name)))))
    (if (file-executable-p local) local "pvs"))
  "PVS launcher for `pim-start'."
  :group 'pim :type 'file)

(defcustom pim-server-port 23456
  "Preferred loopback port.  PVS may select the next available port."
  :group 'pim :type 'integer)

(defcustom pim-server-arguments '("-q")
  "Extra startup arguments for `pim-start'.
By default skip user Lisp initializations, which may change the prover."
  :group 'pim :type '(repeat string))

(defvar pim-connection-hook nil
  "Functions run with the control RPC and nil on discovery, or a close reason.")

(defvar pim--server nil "Local process started by PIM, if any.")
(defvar pim--control nil "Connection for source operations and interrupts.")
(defvar pim--methods nil "Methods reported by the connected server.")

(defun pim--control ()
  "Return the current connected and initialized control channel."
  (unless (and pim--control (eq (pim-rpc-state pim--control) 'open) pim--methods)
    (user-error "Connect first with M-x pim-start or M-x pim-connect"))
  pim--control)

(defun pim--report (reason)
  (pim-log "%s" reason)
  (message "PIM: %s" reason))

(defun pim--ensure-idle ()
  (when (or (seq-some #'pim-session-live-p pim-sessions)
            (and pim--control (> (hash-table-count (pim-rpc-pending pim--control)) 0)))
    (user-error "PIM has active requests or proofs. Finish them before disconnecting")))

(defun pim-disconnect ()
  "Disconnect PIM without shutting down PVS."
  (interactive)
  (pim--ensure-idle)
  (pim-rpc-close pim--control)
  (setq pim--methods nil pim--control nil))

(defun pim--connected (rpc &optional reload)
  "Discover methods on RPC, keeping an existing connection on a failed RELOAD."
  (let ((failed (if reload #'pim--report (apply-partially #'pim-rpc-close rpc))))
    (pim-rpc-call
     rpc "list-methods" []
     (lambda (methods)
       (if-let ((missing (seq-remove (lambda (m) (seq-contains-p methods m))
                                     '("typecheck" "prove-formula" "proof-command" "prover-status"))))
           (funcall failed (format "Missing PVS methods: %s" (string-join missing ", ")))
         (setq pim--methods methods)
         (pim--report (if reload (format "Reloaded PIM · %d methods" (length methods))
                        (format "Connected to %s" (pim-rpc-url rpc))))
         (run-hook-with-args 'pim-connection-hook rpc nil)))
     failed)))

;;;###autoload
(defun pim-connect (url)
  "Attach to a trusted PVS WebSocket server at URL."
  (interactive (list (read-string "PVS WebSocket URL: "
                                  (or (and pim--server (process-get pim--server 'url))
                                      (format "ws://127.0.0.1:%d/" pim-server-port)))))
  (pim-disconnect)
  (pim--attach url))

(defun pim--attach (url &optional server attempts)
  ;; Clack can print its port before its listener thread accepts clients.
  ;; Only retry the initial handshake, never a request or a proof step.
  (setq pim--control
        (pim-rpc-open
         url #'pim--connected
         (lambda (rpc reason)
           (when (eq rpc pim--control) (setq pim--methods nil))
           (if (and server (> attempts 1) (zerop (pim-rpc-serial rpc))
                    (equal reason "Connection closed"))
               (run-at-time
                0.15 nil
                (lambda ()
                  (when (and (eq rpc pim--control) (process-live-p server))
                    (pim--attach url server (1- attempts)))))
             (when (eq rpc pim--control)
               (run-hook-with-args 'pim-connection-hook rpc reason))
             (pim--report (format "%s — %s" url reason)))))))

(defun pim--server-output (process output)
  ;; Use the port PVS actually bound.  Connecting to the requested port
  ;; unconditionally could attach to another instance.
  (when-let ((buffer (process-buffer process)))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (goto-char (point-max))
        (insert output)
        (unless (process-get process 'url)
          (goto-char (point-min))
          (when (re-search-forward "^Listening on 127\\.0\\.0\\.1:\\([0-9]+\\)\\." nil t)
            (let ((url (format "ws://127.0.0.1:%s/" (match-string 1))))
              (process-put process 'url url)
              (when (and (eq process pim--server) (not pim--control))
                (pim--attach url process 10)))))))))

;;;###autoload
(defun pim-start ()
  "Start one headless PVS process in the current directory and connect."
  (interactive)
  (when (file-remote-p default-directory) (user-error "Choose a local PVS workspace"))
  (when (process-live-p pim--server) (user-error "PIM already started a server"))
  (when (and pim--control (not (eq (pim-rpc-state pim--control) 'closed)))
    (user-error "Already connected or connecting. Use M-x pim-disconnect first"))
  (pim-disconnect)
  (let ((buffer (get-buffer-create "*PIM server*")))
    (with-current-buffer buffer
      (special-mode)
      (let ((inhibit-read-only t)) (erase-buffer)))
    (setq pim--server
          (make-process
           :name "PIM server" :buffer buffer :connection-type 'pipe
           :command (append (list pim-pvs-program "-raw") pim-server-arguments
                            (list "-port" (number-to-string pim-server-port)))
           :coding 'utf-8-unix :filter #'pim--server-output
           :sentinel (lambda (proc event)
                       (when (and (eq proc pim--server) (not (process-live-p proc)))
                         (setq pim--server nil)
                         (pim--report (format "Server %s. See *PIM server*"
                                              (string-trim event)))))))
    (message "Starting PVS in %s. See *PIM server*" default-directory)))

(defun pim-stop ()
  "Stop only the local PVS process started by `pim-start'."
  (interactive)
  (unless (process-live-p pim--server) (user-error "No PIM-owned server"))
  (pim--ensure-idle)
  (when (and pim--control (equal (pim-rpc-url pim--control) (process-get pim--server 'url)))
    (pim-disconnect))
  ;; Let the owned launcher stop the listener before its standard input
  ;; closes.  A bare EOF can tear down Hunchentoot during thread cleanup.
  (process-send-string pim--server "(pvs-ws:stop-pvs-server)\n")
  (process-send-eof pim--server))

(defun pim-list-sessions ()
  "List native sessions on the server without taking control of them."
  (interactive)
  (pim-rpc-call
   (pim--control) "prover-status" []
   (lambda (rows)
     (with-help-window "*PIM sessions*"
       (princ "PVS proof sessions\n\n")
       (if (zerop (length rows))
           (princ "No live sessions.\n")
         (seq-doseq (row rows)
           (princ (format "%-30s %s\n" (plist-get row :proof-id)
                          (plist-get row :status)))))))
   #'pim--report))

(provide 'pim-server)
;;; pim-server.el ends here
