;;; pim-rpc.el --- Asynchronous PVS JSON-RPC over WebSockets -*- lexical-binding: t; -*-

;; Each socket carries its own request IDs.  A native PVS proof ID lives
;; across many requests and is never used to dispatch a JSON-RPC reply.

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'websocket)

(defgroup pim nil
  "Experimental PVS interface."
  :group 'languages
  :prefix "pim-")

(defcustom pim-request-timeout 180
  "Seconds to wait for a reply, or nil to wait indefinitely.
A timeout closes the affected connection.  PVS might still be working."
  :type '(choice integer (const nil)))

(cl-defstruct (pim-rpc (:constructor pim-rpc--new))
  url socket (state 'connecting) (serial 0) fragments timer on-close
  (pending (make-hash-table :test #'eql)))

(defvar pim-log-hook nil "Hook run after appending a PIM log entry.")

(defun pim-log (format-string &rest args)
  "Append a timestamped entry to the PIM event log."
  (with-current-buffer (get-buffer-create "*PIM log*")
    (unless (derived-mode-p 'special-mode) (special-mode))
    (let ((inhibit-read-only t))
      (goto-char (point-max))
      (insert (format-time-string "%T  ") (apply #'format format-string args) "\n")))
  (run-hooks 'pim-log-hook))

(defun pim-show-log ()
  "Display PVS messages and connection events."
  (interactive)
  (pop-to-buffer (get-buffer-create "*PIM log*"))
  (goto-char (point-max)))

(defun pim-rpc--invoke (function &rest args)
  ;; A display error must never stop delivery of subsequent frames.
  (condition-case err
      (apply function args)
    (error (pim-log "Callback error: %s" (error-message-string err))
           (message "PIM: %s" (error-message-string err)))))

(defun pim-rpc-close (rpc &optional reason)
  "Close RPC and fail each outstanding request once, without replay."
  (when (and rpc (not (eq 'closed (pim-rpc-state rpc))))
    (setf (pim-rpc-state rpc) 'closed)
    (when-let ((timer (pim-rpc-timer rpc))) (cancel-timer timer))
    (when-let ((ws (pim-rpc-socket rpc)))
      (let ((process (websocket-conn ws)))
        (when (process-live-p process)
          ;; websocket.el 1.16 sends an unmasked empty close frame.  PVS
          ;; rejects it, so include the required client mask even at length 0.
          (when (eq 'open (websocket-ready-state ws))
            (ignore-errors
              (process-send-string process
                                   (concat (unibyte-string #x88 #x80)
                                           (websocket-genbytes 4)))))
          (delete-process process))))
    (let ((why (or reason "Disconnected"))
          (pending (pim-rpc-pending rpc)))
      (maphash (lambda (_id entry)
                 (when (nth 2 entry) (cancel-timer (nth 2 entry)))
                 (pim-rpc--invoke (nth 1 entry) why))
               pending)
      (clrhash pending)
      (when (pim-rpc-on-close rpc)
        (pim-rpc--invoke (pim-rpc-on-close rpc) rpc why)))))

(defun pim-rpc--error-text (err)
  (let* ((data (plist-get err :data))
         (place (and (listp data) (plist-get data :place)))
         (file (and (listp data) (plist-get data :file_name))))
    (string-join
     (delq nil (list (when file
                       (if (and (vectorp place) (>= (length place) 2))
                           (format "%s:%s:%s" file (aref place 0) (aref place 1))
                         file))
                     (plist-get err :message)
                     (if (stringp data) data (plist-get data :error_string))))
     " — ")))

(defun pim-rpc--receive (rpc packet &optional text)
  "Dispatch one decoded PACKET on RPC.
PVS sends pvsMessage events with the originating request's ID and a
top-level message.  Only a result (including null) or error finishes it."
  (let* ((id (plist-get packet :id))
         (method (plist-get packet :method))
         (entry (gethash id (pim-rpc-pending rpc))))
    (cond
     (method
      (pim-log "%s [%s] %s" method id
               (or (plist-get packet :message) (plist-get packet :params))))
     ((and (null id) (plist-get packet :error))
      (pim-rpc-close rpc (pim-rpc--error-text (plist-get packet :error))))
     ((not entry) (pim-log "Ignoring unexpected reply ID %s" id))
     ((or (plist-member packet :result) (plist-get packet :error))
      (remhash id (pim-rpc-pending rpc))
      (when (nth 2 entry) (cancel-timer (nth 2 entry)))
      (if-let ((err (plist-get packet :error)))
          (pim-rpc--invoke (nth 1 entry) (pim-rpc--error-text err))
        ;; A plist represents {} and null identically. The request console
        ;; needs lossless JSON values, including nested empty objects.
        (pim-rpc--invoke (car entry)
                         (if (and text (eq (nth 3 entry) 'json))
                             (gethash "result" (json-parse-string text))
                           (plist-get packet :result)))))
     (t (pim-rpc-close rpc "Malformed JSON-RPC response")))))

(defun pim-rpc--frame (rpc frame)
  ;; A multi-byte character can straddle two WebSocket frames.
  (push (websocket-frame-payload frame) (pim-rpc-fragments rpc))
  (when (websocket-frame-completep frame)
    (let* ((bytes (apply #'concat (nreverse (pim-rpc-fragments rpc))))
           (text (decode-coding-string bytes 'utf-8)))
      (setf (pim-rpc-fragments rpc) nil)
      (pim-rpc--receive rpc (json-parse-string text :object-type 'plist :null-object nil)
                        text))))

(defun pim-rpc-open (url ready closed)
  "Connect to URL asynchronously.  Call READY with RPC on success.
Call CLOSED with RPC and a reason on any close, including setup failure."
  (let ((rpc (pim-rpc--new :url url :on-close closed)))
    (setf (pim-rpc-timer rpc)
          (run-at-time 10 nil #'pim-rpc-close rpc "WebSocket handshake timed out"))
    (condition-case err
        (setf (pim-rpc-socket rpc)
              (websocket-open
               url :nowait t
               :on-open (lambda (ws)
                          (when (eq (pim-rpc-state rpc) 'connecting)
                            (cancel-timer (pim-rpc-timer rpc))
                            (setf (pim-rpc-state rpc) 'open
                                  (pim-rpc-socket rpc) ws)
                            (funcall ready rpc)))
               :on-message (lambda (_ frame) (pim-rpc--frame rpc frame))
               :on-close (lambda (_) (pim-rpc-close rpc "Connection closed"))
               :on-error (lambda (_ _type error)
                           (pim-rpc-close rpc (error-message-string error)))))
      (error (pim-rpc-close rpc (error-message-string err))))
    rpc))

(defun pim-rpc-call (rpc method params success failure &optional result-format)
  "Send METHOD with positional PARAMS on RPC.
Call SUCCESS with the decoded result or FAILURE with an error string.
With RESULT-FORMAT set to `json', keep objects as hash tables and null as :null."
  (if (not (and rpc (eq (pim-rpc-state rpc) 'open)))
      (funcall failure "No open PVS connection")
    (let* ((id (cl-incf (pim-rpc-serial rpc)))
           (timer (when pim-request-timeout
                    (run-at-time pim-request-timeout nil #'pim-rpc-close rpc
                                 (format "%s timed out. Outcome unknown" method)))))
      (puthash id (list success failure timer result-format) (pim-rpc-pending rpc))
      (condition-case err
          (websocket-send-text
           (pim-rpc-socket rpc)
           (encode-coding-string
            (json-serialize (list :jsonrpc "2.0" :id id :method method :params params))
            'utf-8))
        (error (pim-rpc-close rpc (error-message-string err)))))))

(provide 'pim-rpc)
;;; pim-rpc.el ends here
