;;; pim-mode.el --- Attach a PIM panel to normal PVS -*- lexical-binding: t; -*-

;; Package-Requires: ((emacs "28.1") (websocket "1.16"))

;;; Commentary:
;; M-x pim-mode keeps the PVS source mode and uses its running Lisp
;; process. Loading and refreshing the Lisp patch use ILISP.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(defvar pim--reloading nil "Non-nil while refreshing the running PIM client.")

(eval-and-compile
  (defconst pim--directory
    (file-name-directory (or (bound-and-true-p byte-compile-current-file)
                             load-file-name buffer-file-name))))
(let ((load-path (cons pim--directory load-path)))
  (unless (or (featurep 'websocket) (locate-library "websocket"))
    (push (expand-file-name ".deps/websocket-1.16" pim--directory) load-path))
  (unless (require 'websocket nil t)
    (user-error "Install websocket.el or run make -C %s deps" pim--directory))
  ;; Explicitly reloading this entry point must also pick up edits to the
  ;; client modules. Remove the previous hooks before replacing their code.
  (when (featurep 'pim-mode)
    (when (and (not pim--reloading) (bound-and-true-p pim-mode)) (pim-mode -1))
    (dolist (file '("pim-render" "pim-rpc" "pim-proof" "pim-server"
                    "pvs-interaction-mode" "pim-frame" "pim-tex" "pim-panel"))
      (load (expand-file-name (concat file ".el") pim--directory) nil t)))
  (require 'pvs-interaction-mode)
  (require 'pim-frame)
  (require 'pim-tex))
(require 'pim-panel (expand-file-name "pim-panel" pim--directory))

(declare-function pvs-process "pvs-ilisp")
(declare-function pvs-send-and-wait "pvs-ilisp" (form &optional message status expected))
(declare-function simple-status-pvs "pvs-ilisp" ())

(defvar pvs-error)
(defvar pim-mode)
(defvar pim--host-process nil "The PVS process used to bootstrap the panel.")
(defvar pim--host-url nil)
(defvar pim--force-restart nil)

(defun pim--normal-pvs ()
  (unless (and (fboundp 'pvs-send-and-wait) (fboundp 'pvs-process)
               (process-live-p (pvs-process)))
    (user-error "Start the normal PVS Emacs interface first"))
  (when (or (bound-and-true-p pvs-in-checker)
            (bound-and-true-p pvs-in-evaluator)
            (not (equal (simple-status-pvs) "Done")))
    (user-error "Finish the current PVS command, proof or evaluation first"))
  ;; ILISP sends an interrupt if it sees no prompt, even with an empty queue.
  (when (and (fboundp 'comint-send-results)
             (with-current-buffer (process-buffer (pvs-process))
               (and (bound-and-true-p comint-send-queue)
                    (not (cdr (comint-send-results (car comint-send-queue)))))))
    (user-error "Wait for the prompt in the PVS console"))
  (pvs-process))

(defun pim--load-lisp (&optional restart)
  "Load the bootstrap and method patch through the running PVS console.
When RESTART is non-nil, also restart the listener and return its port."
  (let ((loader (expand-file-name "pim-bootstrap.lisp" pim--directory)))
    (unless (and (file-readable-p loader)
                 (file-readable-p (expand-file-name "json/pvs-json-methods-patch.lisp"
                                                     pim--directory)))
      (user-error "PIM bootstrap or method patch missing in %s" pim--directory))
    (when (and restart (not (and (integerp pim-server-port) (<= 1 pim-server-port 65535))))
      (user-error "Invalid pim-server-port"))
    ;; Keep Clack output and redefinition warnings out of the ILISP result.
    (let* ((pvs-error nil)
           (operation (if restart
                          (format "(pvs-jsonrpc::pim-restart-listener %d)" pim-server-port)
                        "(pvs-jsonrpc::pim-load-methods)"))
           (form (format
                  (concat "(handler-case "
                          "(let* ((*standard-output* (make-broadcast-stream)) "
                          "(*error-output* *standard-output*) (*trace-output* *standard-output*)) "
                          "(load %S :verbose nil :print nil) %s) "
                          "(error (e) (princ-to-string e)))")
                  loader operation))
           (value (pvs-send-and-wait form (if restart "Starting the PIM listener"
                                            "Reloading PIM methods"))))
      (unless (and (integerp value) (> value 0) (or (not restart) (<= value 65535)))
        (user-error "PIM load failed. %s" (or value "See the PVS log")))
      value)))

(defun pim--bootstrap (process)
  (let ((port (pim--load-lisp t)))
    (pim-disconnect)
    (setq pim--host-process process
          pim--host-url (format "ws://127.0.0.1:%d/" port))
    (pim--attach pim--host-url process 10)))

;;;###autoload
(defun pim-reload ()
  "Reload all PIM client sources and the method patch in the current PVS.
Keep the listener, proof sessions, current tab and source selection."
  (interactive)
  (let ((process (pim--normal-pvs))
        (pim--reloading t))
    ;; Remove the old hook list before a new version can redefine it.
    (when pim-mode (pim-info--detach))
    (unwind-protect
        (progn
          (load (expand-file-name "pim-mode.el" pim--directory) nil t t)
          (pim--load-lisp)
          (setq pim-info--schema nil pim-info--context nil)
          (dolist (buffer (buffer-list))
            (with-current-buffer buffer
              (when pim-info--tcc-cache (setq pim-info--tcc-cache nil))))
          (when-let ((panel (get-buffer pim-info--name)))
            (with-current-buffer panel (pim-panel-mode))))
      (when pim-mode (pim-info--attach)))
    (if (and (eq process pim--host-process) pim--control
             (equal (pim-rpc-url pim--control) pim--host-url)
             (eq (pim-rpc-state pim--control) 'open))
        (pim--connected pim--control 'reload)
      (when pim-mode (pim-info--update t))
      (message "Reloaded PIM sources and PVS methods"))))


(defun pim--restart-listener (process)
  (pim--ensure-idle)
  (setq pim-info--connection "Starting listener…")
  (pim-info--render)
  (condition-case err
      (pim--bootstrap process)
    (error (setq pim-info--connection (error-message-string err))
           (pim-info--render)
           (signal (car err) (cdr err)))))

(defun pim-restart ()
  "Reload the method patch and restart the current PVS WebSocket listener.
This disconnects clients of that listener. The Lisp process and workspace
are retained. Active proof sessions are never terminated by this command."
  (interactive)
  (if pim-mode
      (pim--restart-listener (pim--normal-pvs))
    (let ((pim--force-restart t)) (pim-mode 1))))

(defun pim-show-panel ()
  "Open or focus the PIM panel on the right of the current frame."
  (interactive)
  (unless pim-mode (pim-mode 1))
  (select-window (pim-info--show)))

;;;###autoload
(define-minor-mode pim-mode
  "Toggle the PVS panel beside the source in the current Emacs frame.
Enabling starts a patched WebSocket listener in the existing PVS process.
Disabling hides the view and leaves the listener and proof sessions intact.
Use `pim-show-panel' to focus the view and `pim-reload' to reload."
  :global t :group 'pim
  (if (not pim-mode)
      (pim-info--stop)
    (condition-case err
        (let ((process (pim--normal-pvs)))
          (pim-info--start)
          (if (and (not pim--force-restart) (eq process pim--host-process)
                   pim--control (equal (pim-rpc-url pim--control) pim--host-url)
                   (memq (pim-rpc-state pim--control) '(connecting open)))
              (when pim--methods (pim-info--connection-changed pim--control nil))
            (pim--restart-listener process)))
      ((error quit)
       (setq pim-mode nil)
       (pim-info--stop)
       (signal (car err) (cdr err))))))

(provide 'pim-mode)
;;; pim-mode.el ends here
