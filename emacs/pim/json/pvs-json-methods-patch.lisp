;;; pvs-json-methods-patch.lisp --- additional, editor-independent PVS requests
;;;
;;; Load after src/interface/pvs-json-methods.lisp, before starting the server.
;;; See schema/README.md for launch instructions and the wire contract.
;;; Reuses the stock transport, session registry and proof commands.

(in-package :pvs-jsonrpc)

;;; Some PVS operations primarily report to the user.  Keep these channels
;;; separate, and capture them only in the dynamic extent of this call.
;;; Never read a response from the server's terminal or assume confirmation.
(defun pim-report (operation)
  (let* ((documents nil) (messages nil) (warnings nil)
         (*package* (find-package :pvs))
         (*standard-output* (make-string-output-stream))
         (*standard-input* (make-string-input-stream ""))
         (*query-io* (make-two-way-stream *standard-input* *standard-output*))
         (pvs::*to-emacs* nil)
         (pvs::*pvs-emacs-interface* nil)
         (pvs::*pvs-websocket-interface* t)
         (pvs::*suppress-msg* t)
         (pvs::*show-proofs-info* nil)
         (pvs::*displayed-proofs* nil)
         (pvs::*pvs-y-or-n-hook*
           (lambda (message &rest options)
             (declare (ignore options))
             (error "PVS requires confirmation: ~a" message)))
         (pvs::*pvs-message-hook* (lambda (text) (push text messages)))
         (pvs::*pvs-warning-hook* (lambda (text) (push text warnings)))
         (pvs::*pvs-buffer-hook*
           (lambda (name text &optional display read-only append kind)
             (declare (ignore display read-only))
             (push (obj `(("title" . ,(princ-to-string name))
                          ("text" . ,(if text (princ-to-string text) ""))
                          ("kind" . ,(when kind (princ-to-string kind)))
                          ("append" . ,(if append t nil))))
                   documents))))
    (let ((value (funcall operation)))
      (obj `(("documents" . ,(coerce (nreverse documents) 'vector))
             ("messages" . ,(coerce (nreverse messages) 'vector))
             ("warnings" . ,(coerce (nreverse warnings) 'vector))
             ("output" . ,(get-output-stream-string *standard-output*))
             ("value" . ,(typecase value
                           (pathname (namestring value))
                           (string (unless documents value))
                           (integer value))))))))

(defmacro pim-reporting (&body body)
  `(pim-report (lambda () ,@body)))

(defun pim-rows (text)
  ;; Several routines in list-decls and status-cmds already serialize JSON.
  ;; Unwrap exactly once and retain literal keys, including hyphens.
  (let ((json:*identifier-name-to-key* #'identity)
        (json:*json-identifier-name-to-lisp* #'identity))
    (map 'vector #'obj (when text (json:decode-json-from-string text)))))

(defun pim-decl-at (file position)
  (pvs:typecheck-file file)
  (let ((node (pvs::get-id-object-at file "pvs" position t)))
    (or (and (pvs::declaration? node) node)
        (and node (pvs::get-decl-associated-with node))
        (error "No declaration at ~a ~s" file position))))

(defun pim-source-decl (file position)
  (let ((decl (pim-decl-at file position)))
    (obj (pvs::json-decl-list decl (pvs::ptype-of decl) (pvs:module decl)))))

(defun pim-read-form (text)
  ;; Match the PVS reader, disabling reader evaluation and rejecting trailing
  ;; forms.  Strategies still run in PVS and require a trusted client.
  (let ((*package* (find-package :pvs))
        (*read-eval* nil))
    (with-input-from-string (in text)
      (let ((form (read in)))
        (unless (and (consp form) (eq in (read in nil in)))
          (error "Expected one nonempty list"))
        form))))

(defun pim-strategy (text default)
  (if text (pim-read-form text) default))

(defun pim-install-proof (formula script)
  ;; Follow install-proof's syntax checking and proof history policy without
  ;; a temporary file, a global edit selection, or a client process.
  (let* ((*package* (find-package :pvs))
         (decl (or (pvs:get-formula-decl formula)
                   (error "Unknown formula ~a" formula)))
         (source (pim-read-form script)))
    (multiple-value-bind (message subform)
        (pvs::check-edited-justification (pvs::remove-leading-comments source))
      (when (or message subform)
        (error "Invalid proof: ~a ~s" message subform)))
    (let* ((tree (pvs::revert-justification
                  (pvs::complete-checkpointed-proof source)))
           (old (pvs:default-proof decl))
           (description (when old (pvs:description old)))
           (proof (or (find tree (pvs:proofs decl) :key #'pvs:script :test #'equal)
                      (if (pvs::tcc-decl? decl)
                          (pvs::make-tcc-proof-info tree (pvs::next-proof-id decl)
                                                    description (pvs::origin decl))
                          (pvs::make-proof-info tree (pvs::next-proof-id decl)
                                                description)))))
      (pushnew proof (pvs:proofs decl))
      (setf (pvs:default-proof decl) proof)
      (unless (pvs::from-prelude? (pvs:module decl))
        (pvs:save-all-proofs (pvs:module decl)))
      (string (pvs:id proof)))))

(defun pim-proof-state (proof-id)
  ;; The worker publishes a list headed by a proofstate before waiting.
  ;; During a step the latest log entry is an input form, not a snapshot.
  (let* ((session (pvs::get-session proof-id))
         (entry (and (typep session 'pvs::proof-session)
                     (pvs::session-alive-p session)
                     (first (pvs::logs session)))))
    (unless (and (consp entry) (typep (first entry) 'pvs::proofstate))
      (error "No waiting proof session ~s" proof-id))
    (first entry)))

(defmacro pim-with-proof-state (state &body body)
  `(let* ((pvs::*ps* ,state)
          (pvs::*in-checker* t)
          (pvs::*current-context* (pvs::context pvs::*ps*))
          (pvs::*top-proofstate*
            (loop for node = pvs::*ps* then (pvs:parent-proofstate node)
                  unless (pvs:parent-proofstate node) return node)))
     ,@body))

(defmacro pim-with-proof (proof-id &body body)
  `(pim-with-proof-state (pim-proof-state ,proof-id) ,@body))

(defun pim-check-keyword (value choices)
  (or (find value choices :test #'string-equal)
      (error "Expected one of ~{~a~^, ~}" choices)))

(defun pim-workspace-files (type)
  (let* ((base *default-pathname-defaults*)
         (files (directory (make-pathname :name :wild :type type :defaults base)
                           #+sbcl :resolve-symlinks #+sbcl nil)))
    (sort (map 'vector #'namestring files) #'string<)))

(defun pim-require-idle ()
  (when (some #'pvs::session-alive-p pvs::*all-sessions*)
    (error "Finish active PVS sessions before this workspace operation")))


(defun pim-library-dirs ()
  ;; Sort namestrings. Some images store pathnames in workspace sessions.
  (sort (mapcar (lambda (ws) (namestring (pvs::path ws)))
                pvs::*all-workspace-sessions*)
        #'string<))

;;; CL-JSON in this image writes Lisp NIL as JSON null and :false as the
;;; string "false". Make actual Boolean results explicit for settings.
(defstruct (pim-boolean (:constructor pim-bool (value))) value)

(defmethod json:encode-json ((boolean pim-boolean)
                             &optional (stream json:*json-output*))
  (write-string (if (pim-boolean-value boolean) "true" "false") stream))

(defun pim-sizes (formulas)
  ;; The legacy printer adds NIL to the total for a missing proof.
  (let ((total 0))
    (let ((rows
            (map 'vector
              (lambda (decl)
                (let ((size (or (pvs::sizeof-proof decl) 0)))
                  (incf total size)
                  (obj `(("formula" . ,(pvs::make-formref decl))
                         ("steps" . ,size)))))
              formulas)))
      (obj `(("total" . ,total) ("proofs" . ,rows))))))

(defun pim-theory-sizes (theories)
  (pim-sizes
    (loop for th in theories
          append (pvs::provable-formulas (pvs:all-decls th)))))

(defun pim-references (identifier &optional target)
  ;; Test occurrences with source positions. This also works for declarations
  ;; containing numeric literals, which the legacy WHEREIS walker can reject.
  (let ((found nil))
    (pvs::do-all-theories
      (lambda (th)
        (dolist (decl (pvs:all-decls th))
          (when (and (pvs::declaration? decl) (pvs:place decl)
                     (not (pvs::generated-by decl)))
            (let ((hit nil))
              (pvs::mapobject
                (lambda (node)
                  (or hit
                      (when (and (pvs::name? node) (pvs:place node)
                                 (string= identifier (pvs:id node))
                                 (or (null target)
                                     (and (pvs::resolutions node)
                                          (eq target (pvs::declaration node)))))
                        (setq hit t))))
                decl)
              (when hit
                (push (obj (pvs::json-decl-list decl (pvs::ptype-of decl) th))
                      found)))))))
    (coerce (nreverse found) 'vector)))

(defun pim-spec (file)
  (let ((path (merge-pathnames file)))
    (unless (or (null (pathname-type path)) (equal (pathname-type path) "pvs"))
      (error "Expected a .pvs file"))
    (make-pathname :type "pvs" :defaults path)))

(defun pim-library-files ()
  (let ((files nil))
    (dolist (ws pvs::*all-workspace-sessions*)
      (maphash (lambda (file entry)
                 (declare (ignore entry))
                 (pushnew (namestring (pim-spec (merge-pathnames file (pvs::path ws))))
                          files :test #'equal))
               (pvs::pvs-files ws)))
    (coerce (sort files #'string<) 'vector)))

(defun pim-source-file (file)
  (let ((path (pim-spec file)))
    (obj `(("file" . ,(namestring path))
           ("text" . ,(uiop:read-file-string path))))))

(defun pim-theory-file (th)
  (if (pvs::from-prelude? th)
      (merge-pathnames (if (member th (pvs::pvsio-prelude-theories))
                           "lib/pvsio_prelude.pvs" "lib/prelude.pvs")
                       pvs::*pvs-path*)
      (pim-spec (pvs::pvs-filename th))))

(defun pim-theory-text (th)
  (destructuring-bind (first-line start last-line end) (pvs:place-list th)
    (with-open-file (source (pim-theory-file th))
      (with-output-to-string (out)
        (loop for n from 1 to last-line for line = (read-line source)
              when (>= n first-line) do
                (when (> n first-line) (terpri out))
                (write-string line out :start (if (= n first-line) start 0)
                              :end (when (= n last-line) end)))))))

(defun pim-source-theory (theory)
  (let ((th (or (pvs::get-theory theory) (error "Unknown theory ~a" theory))))
    (obj `(("id" . ,(string (pvs:id th)))
           ("file" . ,(namestring (pim-theory-file th)))
           ("place" . ,(pvs:place-list th))
           ("text" . ,(pim-theory-text th))))))

(defun pim-alltt (th)
  (let ((text
          (with-output-to-string (out)
            (loop for ch across (pim-theory-text th) do
              (case ch
                ((#\{ #\}) (write-char #\\ out) (write-char ch out))
                (#\\ (write-string "\\textbackslash{}" out))
                (#\^ (write-string "\\textasciicircum{}" out))
                (t (write-char ch out)))))))
    (obj `(("name" . ,(format nil "~a-alltt.tex" (pvs:id th)))
           ("text" . ,text)))))

(defun pim-local-imports (theory)
  (let ((root (pvs:get-typechecked-theory theory)))
    (remove-if-not (lambda (th)
                     (pvs::file-equal (pvs::context-path th)
                                      (pvs::context-path root)))
                   (pvs::collect-theory-usings root))))

(defun pim-dependencies (file)
  (pvs:typecheck-file file)
  (map 'vector (lambda (name) (namestring (pim-spec name)))
       (pvs::get-pvs-file-dependencies file)))

(defun pim-dump (file)
  ;; A portable PVS dump includes workspace files only, never dotfiles
  ;; or executable startup settings from the server user's home directory.
  (with-output-to-string (out)
    (format out "%% PVS ~a~%" pvs::*pvs-version*)
    (loop for spec across (pim-dependencies file) do
      (dolist (type '("pvs" "prf"))
        (let ((path (make-pathname :type type :defaults spec)))
          (when (probe-file path)
            (format out "~%$$$~a~%~a" (file-namestring path)
                    (uiop:read-file-string path))))))))

(defun pim-undump (text)
  ;; Return the entries for review. Do not evaluate the header or trust paths.
  (let ((entries nil) (name nil) (start nil))
    (flet ((finish (end)
             (when name
               (push (obj `(("name" . ,name)
                            ("text" . ,(subseq text start (max start end)))))
                     entries))))
      (loop for pos = 0 then (1+ end)
            while (< pos (length text))
            for end = (or (position #\Newline text :start pos) (length text))
            when (and (<= (+ pos 3) end)
                      (string= "$$$" text :start2 pos :end2 (+ pos 3)))
              do (finish (1- pos))
                 (setf name (string-right-trim '(#\Return) (subseq text (+ pos 3) end))
                       start (min (length text) (1+ end))))
      (finish (length text)))
    (unless entries (error "No PVS dump entries found"))
    (coerce (nreverse entries) 'vector)))

(defun pim-html (file include-prelude all force)
  ;; The normal directory creator asks on the terminal even in a WebSocket
  ;; process. Prepare just the output directory requested by this operation.
  (unless pvs::*pvs-url-mapping*
    (ensure-directories-exist (merge-pathnames "pvshtml/" *default-pathname-defaults*)))
  (let ((pvs::*pvs-path* (namestring pvs::*pvs-path*)))
    (pvs::html-pvs-file file include-prelude all force)))

;;; A replay can produce intermediate nodes whose status flag is a number.
;;; The stock encoder calls STRING and STRING= on the raw flag and loses the
;;; whole reply. Retain its node order and normalize only the wire markers.
(defun read-intermediate-proof-states (commentary id)
  (let ((nodes (filter-intermediate-proof-states-from-commentary commentary)))
    (when nodes
      (let* ((first (car nodes))
             (parent (unless (and (equal (princ-to-string (pvs:status-flag first)) "!")
                                  (null (pvs:x-subgoals first)))
                       (pvs:parent-proofstate first)))
             (states (loop for ps in (if parent (cons parent nodes) nodes)
                           append (pvs2alist-ps ps nil id
                                                (princ-to-string (pvs:status-flag ps)))))
             (last (last states)))
        (when last
          (setf (car last)
                (acons "commentary"
                       (mapcar (lambda (entry) (pvs:strim (princ-to-string entry)))
                               commentary)
                       (car last))))
        states))))

;;; Check proposed declarations in one request. The classic two-stage code
;;; stores a selection in global variables between calls. Here the target and
;;; proposed text travel together, and the client owns the final source edit.
(defun pim-declaration-edit (file line text replace-p)
  (pvs:typecheck-file file)
  (let* ((theory (or (pvs::find-theory-at file line)
                     (error "No theory at line ~d" line)))
         (target (pvs::get-decl-at line t (list theory)))
         (previous (pvs::previous-decl target theory))
         (pvs::*tc-add-decl* t)
         (pvs::*current-context*
           (cond (replace-p (pvs::context theory))
                 (previous (pvs::decl-context previous))
                 (target (pvs::decl-context target t))
                 (t (pvs::context theory))))
         (assuming-p (member (or target previous) (pvs::assuming theory)))
         (decls (pvs::parse :string text :nt (if assuming-p 'pvs::assumings 'pvs::theory-part)))
         (place (if target (pvs:place-list target) (list line 0 line 0))))
    (unless decls (error "Expected a PVS declaration"))
    (if replace-p
        (progn
          (unless (and (typep target '(or pvs::const-decl pvs::formula-decl))
                       (not (pvs::chain? target)))
            (error "Expected a single formula or constant at line ~d" line))
          (pvs::verify-mod-decl target decls)
          (pvs::typecheck-mod-decls decls target)
          (when (and (pvs::typed-declaration? target)
                     (not (pvs::tc-eq (pvs::type target) (pvs::type (car decls)))))
            (error "A replacement must preserve the type of ~a" (pvs:id target))))
        (progn
          (pvs::typecheck-new-decls decls)
          (setf text (format nil "~a~%~v@t" text (second place))
                place (list (first place) (second place) (first place) (second place)))))
    (obj `(("file" . ,file) ("place" . ,place) ("text" . ,text)))))

(defun pim-latex-prelude (directory)
  ;; Supply an explicit target directory. Some prelude declarations (notably
  ;; decl_params in PVS 8.1) have no working pp-tex specialization.
  (let* ((dir (uiop:ensure-directory-pathname
                (merge-pathnames (or directory "prelude-tex/"))))
         (target (namestring dir))
         (pvs::*latex-files* nil))
    (ensure-directories-exist dir)
    (pvs::get-tex-substitutions nil)
    (dolist (th pvs::*prelude-theories*)
      (handler-case (pvs::latex-print-theory th nil nil target)
        (pvs:pvs-error (condition)
          (unless (equal (pvs:message condition) "LaTeX generation error")
            (error condition))
          (let* ((name (string (pvs:id th)))
                 (file (make-pathname :name name :type "tex" :defaults dir))
                 (source (jo-object (pim-alltt th))))
            (pvs::pvs-warning "Using alltt source for ~a: ~a" name
                              (pvs::error-string condition))
            (with-open-file (out file :direction :output :if-exists :supersede)
              (format out "\\begin{alltt}~%~a~%\\end{alltt}~%"
                      (cdr (assoc "text" source :test #'string=))))
            (pushnew name pvs::*latex-files* :test #'string=)))))
    (pvs::latex-print-finish "prelude" target)))

;;; Corrections for headless servers

(defun pim-source-release (version revision)
  "Look for a stable PVS release in the history of this source checkout."
  (when (and revision (cl-ppcre:scan "^[0-9]+[.][0-9]+$" version))
    (let* ((number (format nil "~a[.][1-9][0-9]*" (cl-ppcre:quote-meta-chars version)))
           (tag-pattern (format nil "^pvs~a$" number))
           (announcement (format nil "^PVS ~a$" number)))
      (flet ((git (&rest args)
               (ignore-errors
                 (uiop:run-program (cons "git" args) :directory pvs::*pvs-path*
                                   :output :lines :error-output nil))))
        ;; Git descriptions synthesized by PVS can end in ".0" even when
        ;; no release tag was fetched. Only accept an actual stable tag or
        ;; the exact release line in an upstream merge message.
        (or (loop for tag in (git "tag" "--merged" revision "--sort=-version:refname"
                                  "--list" (format nil "pvs~a.*" version))
                  when (cl-ppcre:scan tag-pattern tag) return (subseq tag 3))
            (loop for line in (git "log" "--merges" "-1" "--format=%B" "--extended-regexp"
                                   (format nil "--grep=~a" announcement) revision "--")
                  when (cl-ppcre:scan announcement line) return (subseq line 4)))))))

(defun pim-image-release (version source-revision source-release)
  "Resolve the Git description saved in the image at build time."
  (let ((description (and (boundp 'pvs::*pvs-git-describe*) pvs::*pvs-git-describe*)))
    (when (stringp description)
      (or (cl-ppcre:register-groups-bind (revision) ("-g([0-9a-f]+)$" description)
            (if (and source-revision (uiop:string-prefix-p revision source-revision))
                source-release
                (pim-source-release version revision)))
          ;; At an exact tag, git describe omits the commit suffix.
          (cl-ppcre:register-groups-bind (series) ("^pvs([0-9]+[.][0-9]+)[.][1-9][0-9]*$"
                                                 description)
            (when (equal series version) (subseq description 3)))))))

(defrequest pvs-meta-info ()
  "Report installation details and the releases of the running image and source checkout."
  (labels ((portable (value)
             (typecase value
               (pathname (namestring value))
               (cons (cons (portable (car value)) (portable (cdr value))))
               (t value))))
    (let* ((meta (pvs:pvs-meta-info))
           (vcs (cdr (assoc "version-control" meta :test #'equal)))
           (revision (cdr (assoc "long-hash" vcs :test #'equal)))
           (release (pim-source-release pvs::*pvs-version* revision))
           (image (pim-image-release pvs::*pvs-version* revision release)))
      (when release (push (cons "source-release" release) meta))
      (when image (push (cons "image-release" image) meta))
      (portable meta))))

(defrequest proof-status (formula)
  "Return the recorded proof status, or null when no proof or status has been recorded."
  (let* ((decl (or (pvs:get-formula-decl formula)
                   (error "Unknown formula ~a" formula)))
         (status (pvs::proof-status decl)))
    (when status (string-downcase status))))

;;; Workspace, PVS installation and libraries

(defrequest pvs-version ()
  "Return the running PVS version."
  (princ-to-string pvs::*pvs-version*))

(defrequest whereis-pvs ()
  "Return the installation directory used by the server."
  (namestring pvs::*pvs-path*))

(defrequest context-path ()
  "Return the path of the current workspace on the server."
  (namestring *default-pathname-defaults*))

(defrequest list-pvs-files ()
  "List the .pvs sources in the current workspace, including files not yet parsed."
  (pim-workspace-files "pvs"))

(defrequest list-theories (&optional directory)
  "List known theory identifiers with their source files in this workspace or the supplied directory."
  (map 'vector (lambda (pair)
                 (obj (list (cons "id" (first pair))
                            (cons "file" (second pair)))))
       (pvs::context-files-and-theories directory)))

;;; Source text and portable exports

(defrequest find-theory (theory)
  "Return the original text, file and source range for a loaded theory."
  (pim-source-theory theory))

(defrequest view-library-theory (theory)
  "Return the original text, file and source range for a loaded library theory."
  (pim-source-theory theory))

(defrequest view-prelude-theory (theory)
  "Return the original text, file and source range for a prelude theory."
  (pim-source-theory theory))

(defrequest view-library-file (file)
  "Read the specified PVS source file on the server."
  (pim-source-file file))

(defrequest find-pvs-file (file)
  "Read the specified PVS source file on the server."
  (pim-source-file file))

(defrequest view-prelude-file ()
  "Return the standard prelude file and its contents."
  (pim-source-file (merge-pathnames "lib/prelude.pvs" pvs::*pvs-path*)))

(defrequest get-pvs-file-dependencies (file)
  "Typecheck a root file and list its source dependencies in this workspace, including the root."
  (pim-dependencies file))

(defrequest dump-pvs-files (file)
  "Export a PVS text dump containing local source dependencies and any corresponding .prf files."
  (pim-dump file))

(defrequest undump-pvs-files (dump)
  "Split a PVS dump into named documents without writing files or executing its header."
  (pim-undump dump))

(defrequest alltt-theory (theory)
  "Render a theory for a LaTeX alltt environment. Return a suggested filename and escaped text."
  (vector (pim-alltt (pvs:get-typechecked-theory theory))))

(defrequest alltt-pvs-file (file)
  "Render each theory of a file for LaTeX alltt."
  (map 'vector #'pim-alltt (pvs:typecheck-file file)))

(defrequest alltt-importchain (theory)
  "Render the local import closure of a theory for LaTeX alltt."
  (map 'vector #'pim-alltt (pim-local-imports theory)))

;;; Workspace maintenance and library loading

(defrequest save-context ()
  "Persist the current workspace metadata to .pvscontext."
  (pim-reporting
    (pvs::save-context)))

(defrequest clear-all-workspaces (&optional empty-context delete-binfiles)
  "Clear all workspace caches. Optionally empty .pvscontext or remove compiled files."
  (pim-require-idle)
  (pim-reporting
    (pvs::clear-all-workspaces :empty-pvs-context empty-context
                               :delete-binfiles delete-binfiles)))

(defrequest delete-pvs-file (file &optional delete-source)
  "Remove a source from the workspace. Delete the file on disk only when delete-source is true."
  (pim-require-idle)
  (pim-reporting
    (check-type delete-source boolean)
    (pvs::delete-pvs-file file delete-source)))

(defrequest delete-theory (theory)
  "Remove the theory from the PVS workspace and preserve orphaned proofs. Source text is unchanged."
  (pim-require-idle)
  (pim-reporting
    (pvs::delete-theory theory)))

(defrequest pvs-add-library-path (directory)
  "Add a directory to the PVS library search path."
  (pim-reporting
    (if (member directory pvs:*pvs-library-path* :test #'pvs::file-equal)
        (pvs::pvs-message "~a is already in the library path" directory)
        (pvs::add-library-path directory))))

(defrequest load-prelude-library (library &optional force)
  "Load a library into the prelude, optionally reloading it."
  (pim-require-idle)
  (pim-reporting
    (pvs::load-prelude-library library force)))

(defrequest remove-prelude-library (library)
  "Remove a prelude library from this workspace."
  (pim-require-idle)
  (pim-reporting
    (pvs::remove-prelude-library library)))

(defrequest list-prelude-libraries ()
  "List paths of libraries loaded into the current prelude."
  (map 'vector #'namestring (pvs::current-prelude-libraries)))

(defrequest pvs-load-patches ()
  "Load local PVS Lisp patches into the running server. Requires trusted patch files."
  (pim-require-idle)
  (pim-reporting
    (pvs::load-pvs-patches)))

(defrequest pvs-garbage-collect ()
  "Request a full Lisp garbage collection."
  (pim-reporting
    #+sbcl (sb-ext:gc :full t)
    #+allegro (excl:gc t)
    #-(or sbcl allegro) (error "Unsupported Lisp implementation")))

(defrequest pvs-remove-bin-files (confirm)
  "Delete compiled .bin files in the current workspace and pvsbin. Return removed paths."
  (pim-require-idle)
  (unless (eq confirm t) (error "Explicit confirmation required"))
  (let* ((base *default-pathname-defaults*)
         (files (concatenate 'vector (pim-workspace-files "bin")
                  (let ((*default-pathname-defaults* (merge-pathnames "pvsbin/" base)))
                    (pim-workspace-files "bin")))))
    (dolist (file (coerce files 'list))
      (unless (and (equal (pathname-type file) "bin")
                   (member (uiop:pathname-directory-pathname file)
                           (list base (merge-pathnames "pvsbin/" base)) :test #'equal))
        (error "Unexpected cache path ~a" file)))
    (map nil #'delete-file files)
    files))

;;; Typechecking, inspection and source navigation

(defrequest typecheck-prove (file &optional force)
  "Typecheck a source file and attempt its TCCs. Return the same theory summaries as typecheck."
  (json-theories (pvs:typecheck-file file force t nil)))

(defrequest typecheck-importchain (file &optional force)
  "Typecheck a source file and its imports. Return the same theory summaries as typecheck."
  (json-theories (pvs:typecheck-file file force nil t)))

(defrequest typecheck-prove-importchain (file &optional force)
  "Typecheck a source file and its imports and attempt its TCCs. Return the same theory summaries as typecheck."
  (json-theories (pvs:typecheck-file file force t t)))

(defrequest show-declaration (file position)
  "Resolve the identifier at the given source position to its declaration, including printed text and location."
  (pim-source-decl file position))

(defrequest goto-declaration (file position)
  "Resolve the identifier at the given source position to its declaration, including printed text and location."
  (pim-source-decl file position))

(defrequest list-declarations (theory)
  "List declarations visible from a typechecked theory."
  (pim-rows (pvs::list-declarations theory)))

(defrequest usedby-proofs (file line)
  "Find proofs that use the declaration on the given source line."
  (pvs:typecheck-file file)
  (pim-rows (pvs::usedby-proofs file "pvs" line)))

(defrequest unusedby-proof-of-formula (file line)
  "List declarations unused in the proof at this source line."
  (pvs:typecheck-file file)
  (pim-rows (pvs::unusedby-proof-of-formula file "pvs" line)))

(defrequest unusedby-proofs-of-formulas (formulas theory)
  "List declarations unused by a set of formulas resolved in a root theory."
  (pim-rows (pvs::unusedby-proofs-of-formulas formulas theory)))

(defrequest whereis-identifier-used (identifier)
  "Find source references by spelling across loaded theories."
  (pim-references identifier))

(defrequest whereis-declaration-used (file position)
  "Find loaded declarations referring to the same declaration as the indicated name."
  (let ((decl (pim-decl-at file position)))
    (pim-references (pvs:id decl) decl)))

(defrequest select-pvs-subterm (file position)
  "Return source subterms containing this position, with their printed text and source ranges."
  (pvs:typecheck-file file)
  (map 'vector (lambda (term)
                 (obj `(("text" . ,(pvs:str term))
                        ("place" . ,(pvs:place-list term)))))
       (pvs::get-subterms-at-place file (first position) (second position))))

(defrequest show-expanded-form (file start &optional end all)
  "Expand a source term. Set all to include all theory qualifications."
  (pim-reporting
    (pvs:typecheck-file file)
    (pvs::show-expanded-form file "pvs" start (or end start) all)))

(defrequest show-declaration-tccs (file line &optional unproved)
  "Show TCCs generated by a declaration, optionally only those still unproved."
  (pim-reporting
    (pvs:typecheck-file file)
    (pvs::show-declaration-tccs file "pvs" line unproved)))

(defrequest show-theory-warnings (theory)
  "Report warnings recorded while processing the theory."
  (pim-reporting
    (pvs::show-theory-warnings theory)))

(defrequest show-theory-messages (theory)
  "Report messages recorded while processing the theory."
  (pim-reporting
    (pvs::show-theory-messages theory)))

(defrequest show-theory-conversions (theory)
  "Report conversions recorded while processing the theory."
  (pim-reporting
    (pvs::show-theory-conversions theory)))

(defrequest show-pvs-file-warnings (file)
  "Report warnings recorded while processing the file."
  (pim-reporting
    (pvs::show-pvs-file-warnings file)))

(defrequest show-pvs-file-messages (file)
  "Report messages recorded while processing the file."
  (pim-reporting
    (pvs::show-pvs-file-messages file)))

(defrequest show-pvs-file-conversions (file)
  "Report conversions recorded while processing the file."
  (pim-reporting
    (pvs::show-pvs-file-conversions file)))

(defrequest add-declaration (file line source)
  "Typecheck proposed declarations before the indicated line. Return an edit without changing the source file."
  (pim-require-idle)
  (pim-declaration-edit file line source nil))

(defrequest modify-declaration (file line source)
  "Typecheck proposed replacement text for a constant or formula. Return an edit without changing the source file."
  (pim-require-idle)
  (pim-declaration-edit file line source t))

;;; Formatting and translation

(defrequest prettyprint-declaration (file position)
  "Pretty-print the declaration containing a source position. Read the replacement text from output."
  (pim-reporting
    (pvs::prettyprint-region file position)))

(defrequest prettyprint-region (file start end)
  "Pretty-print declarations in a source range. PVS emits replacements in reverse source order."
  (pim-reporting
    (pvs::prettyprint-region file start end)))

(defrequest prettyprint-theory (theory file)
  "Pretty-print a theory from a file without writing the replacement to disk."
  (pim-reporting
    (pvs::prettyprint-theory theory file)))

(defrequest prettyprint-pvs-file (file)
  "Return the formatted source as a document without changing the file."
  (pim-reporting
    (pvs::prettyprint-pvs-file file)))

(defrequest theory-element-string (theory identifier)
  "Pretty-print one element of a theory by identifier."
  (or (pvs::pp-theory-element theory identifier) (error "Unknown element ~a" identifier)))

(defrequest latex-prelude (&optional directory)
  "Generate prelude LaTeX under the chosen directory or prelude-tex/. Unsupported declarations use alltt source with a warning."
  (pim-require-idle)
  (pim-reporting
    (pim-latex-prelude directory)))

(defrequest latex-proof (output-file &optional terse show-substitutions)
  "Generate a LaTeX rendering of the last proof, optionally including substitutions."
  (pim-reporting
    (pvs::latex-proof output-file terse show-substitutions)))

(defrequest alltt-proof (output-file &optional terse)
  "Write the last proof using the LaTeX alltt environment."
  (pim-reporting
    (pvs::alltt-proof output-file terse)))

(defrequest html-pvs-file (file &optional include-prelude all force)
  "Write HTML for a source file with optional prelude operator links, dependencies and regeneration."
  (pim-reporting
    (pim-html file include-prelude all force)))

(defrequest html-pvs-files (files &optional include-prelude all force)
  "Write HTML for each supplied PVS source file."
  (pim-reporting
    (dolist (file files)
      (pim-html file include-prelude all force))))

(defrequest pvs-c-file (file)
  "Generate C code for the given file on the server."
  (pim-reporting
    (pvs::pvs2c-pvs-file file)))

(defrequest pvs-c-theory (theory)
  "Generate C code for the given theory on the server."
  (pim-reporting
    (pvs::pvs2c-theory theory)))

(defrequest pvs-lisp-theory (theory)
  "Generate Common Lisp code for the given theory on the server."
  (pim-reporting
    (pvs::generate-lisp-for-theory theory)))

;;; Status, dependencies and proof reports

(defrequest status-theory (theory)
  "Describe the current parse, typecheck and proof status of a theory."
  (pvs::theory-status-string theory))

(defrequest status-pvs-file (file)
  "Describe the status of the theories in a source file."
  (pim-reporting
    (pvs::status-pvs-file file)))

(defrequest status-importchain (theory &optional brief)
  "Report the status of transitively imported theories."
  (pim-reporting
    (pvs::status-importchain theory brief)))

(defrequest status-importbychain (theory &optional brief)
  "Report the status of theories that depend on this theory."
  (pim-reporting
    (pvs::status-importbychain theory brief)))

(defun pim-formula-status (decl)
  ;; Keep the same eligibility and proof-chain semantics as the PVS summary.
  ;; Non-provable declarations are useful context but do not count as goals.
  (let ((kind (cond ((pvs::tcc-decl? decl) "tcc")
                    ((pvs::axiom? decl) "axiom")
                    ((pvs::assumption? decl) "assumption")
                    (t "formula"))))
    (obj `(("id" . ,(string (pvs:id decl)))
           ("place" . ,(pvs:place decl))
           ("kind" . ,kind)
           ("status" . ,(if (pvs::provable-formula? decl)
                            (string-downcase (pvs::proof-status-symbol decl))
                            "read-only"))))))

(defun pim-inline-start (decl lines)
  ;; PVS records the place of an inline datatype at DATATYPE, after
  ;; its name and colon.  Locate that name without modifying the AST.
  (let* ((place (pvs:place decl))
         (name (string (pvs:id decl)))
         (pattern (format nil "(?<![\\w?])~a(?=\\s*(?:[\\[:]|$))"
                          (cl-ppcre:quote-meta-chars name))))
    (loop for row downfrom (aref place 0) to 1
          for line = (aref lines (1- row))
          for col = (cl-ppcre:scan pattern line :end (or (position #\% line) (length line)))
          when col return (vector row col)
          finally (error "Could not locate datatype ~a in the source" name))))

(defun pim-source-declarations (theory)
  ;; Include VAR declarations (omitted by json-theory) and IMPORTING.
  ;; Collapse a comma chain into one span, starting at its first name.
  (let ((rows nil) (names nil) (start nil) (lines nil))
    (dolist (decl (append (pvs::assuming theory) (pvs::theory theory)))
      (when (and (or (pvs::declaration? decl) (pvs::importing? decl)
                     (pvs::inline-recursive-type? decl))
                 (pvs:place decl) (not (pvs:generated-by decl)))
        (unless start
          (setq start
                (if (pvs::inline-recursive-type? decl)
                    (pim-inline-start
                     decl (or lines (setq lines (coerce (uiop:read-file-lines
                                                         (pim-theory-file theory)) 'vector))))
                    (pvs:place decl))))
        (push (if (pvs::importing? decl)
                  (pvs:str (pvs:theory-name decl))
                  (princ-to-string (or (pvs:id decl) (pvs:kind-of decl))))
              names)
        (unless (and (not (pvs::inline-recursive-type? decl)) (pvs::chain? decl))
          (let ((end (pvs:place decl)))
            (push (obj `(("id" . ,(format nil "~a~{~a~^, ~}"
                                         (if (pvs::importing? decl) "IMPORTING " "")
                                         (nreverse names)))
                         ("place" . ,(vector (aref start 0) (aref start 1)
                                             (aref end 2) (aref end 3)))))
                  rows))
          (setq names nil start nil))))
    (coerce (nreverse rows) 'vector)))

(defrequest source-outline (file)
  "Return the checked theory and declaration spans as written in FILE.
Include assumptions and imports, omit generated declarations and group chains."
  (pvs::with-pvs-file (name) file
    (let ((theories (pvs::get-theories name)))
      (unless (and theories (every #'pvs::typechecked? theories))
        (error "Typecheck ~a before requesting a source outline" file))
      (map 'vector
           (lambda (theory)
             (obj `(("id" . ,(string (pvs:id theory)))
                    ("place" . ,(pvs:place theory))
                    ("decls" . ,(pim-source-declarations theory)))))
           theories))))

;;; TeX documentation for the three specification exports.
;;; Use the checked declaration ranges, never a name search in rendered TeX.
(defvar *pim-tex-sources* nil)
(defvar *pim-tex-preambles* nil)

(defun pim-tex-source (theory)
  (when (and *pim-tex-sources* (pvs:place theory) (pvs::filename theory)
             (not (pvs::from-prelude? theory)) (not (pvs:generated-by theory)))
    (let ((path (pim-theory-file theory)))
      (or (gethash path *pim-tex-sources*)
          (when (probe-file path)
            (setf (gethash path *pim-tex-sources*)
                  (coerce (uiop:read-file-lines path) 'vector)))))))

(defun pim-tex-blocks (theory lines)
  ;; Anchor theory blocks to BEGIN and declaration blocks to the following
  ;; source line. Only complete blocks with a "% |" prefix on each line count.
  (let ((start (1- (aref (pvs:place theory) 0)))
        (end (min (length lines) (aref (pvs:place theory) 2)))
        (blocks (make-hash-table)) first-body-line introduction kind parts)
    (loop for i from start below end
          for line = (string-left-trim '(#\Space #\Tab) (aref lines i))
          for tag = (string-right-trim '(#\Space #\Tab #\Return) line)
          do (when (and (not first-body-line)
                        (cl-ppcre:scan "(?i)^[^%]*\\bBEGIN\\b" line))
               (setq first-body-line (1+ i)))
             (cond
               ((string= tag "% @tex declaration") (setq kind :declaration parts nil))
               ((string= tag "% @tex theory")
                (setq kind (and (eql i first-body-line) :theory)
                      parts nil))
               ((and kind (or (string= line "% |") (uiop:string-prefix-p "% | " line)))
                (push (if (= (length line) 3) "" (subseq line 4)) parts))
               ((and kind (string= tag "% @endtex"))
                (when parts
                  (let ((text (format nil "~{~a~^~%~}" (nreverse parts))))
                    (if (eq kind :theory)
                        (setq introduction text)
                        ;; The following line, in PVS's one-based coordinates.
                        (setf (gethash (+ i 2) blocks) text))))
                (setq kind nil parts nil))
               (t (setq kind nil parts nil))))
    (values introduction blocks)))

(defun pim-tex-fragment (text)
  ;; A complete preview document contributes a body and, if present,
  ;; its packages and definitions.  PVS supplies the outer document.
  (cl-ppcre:register-groups-bind (preamble body)
      ("(?ms)^\\s*\\\\document(?:class|style)\\s*(?:\\[[^]]*\\]\\s*)?\\{[^}]+\\}(.*?)\\\\begin\\{document\\}(.*)\\\\end\\{document\\}" text)
    (unless (cl-ppcre:scan "^\\s*$" preamble)
      (pushnew preamble *pim-tex-preambles* :test #'equal))
    (return-from pim-tex-fragment body))
  text)

;; Only the printer's shallow copy contains these separators.  Use a unique
;; printer token rather than searching the output for a rendered identifier.
(defclass pim-tex-note ()
  ((text :initarg :text :reader pim-tex-text)))

(defvar *pim-tex-separator*)
(defvar *pim-tex-notes*)
(defmethod pvs::chain? ((note pim-tex-note)) nil)
(defmethod pvs:generated-by ((note pim-tex-note)) nil)
(defmethod pvs::pp-tex* ((note pim-tex-note))
  (push (pim-tex-text note) *pim-tex-notes*)
  (write-string *pim-tex-separator*))

(defun pim-tex-decorate (decls lines blocks)
  (let ((result nil))
    (dolist (decl decls)
      (when (and (plusp (hash-table-count blocks))
                 (not (pvs:generated-by decl)) (pvs:place decl))
        (let* ((place (if (pvs::inline-recursive-type? decl)
                          (pim-inline-start decl lines)
                          (pvs:place decl)))
               (line (aref place 0))
               (block (gethash line blocks)))
          (when block
            (push (make-instance 'pim-tex-note :text block) result)
            (remhash line blocks))))
      (push decl result))
    (nreverse result)))

(defun pim-tex-write-note (texts)
  ;; Defer raw TeX to the substitution pass, so Unicode, math delimiters
  ;; and line breaks bypass the PVS symbol formatter.
  (let ((token (pvs::make-new-tex-string 2)))
    (setf (gethash token pvs::*pvs-tex-substitution-hash*)
          (format nil "\\end{alltt}~%~
                       ~{\\begingroup~%\\setlength{\\parindent}{0pt}~%~
                       ~a~%\\par\\endgroup~%~^\\smallskip~%~}~
                       \\begin{alltt}~%"
                  texts))
    (write-string token)))

(defun pim-tex-interleave (spec intro)
  ;; The first BEGIN is the theory's, even with ASSUMING or nested datatypes.
  ;; Consume the pretty-printer's inter-declaration blank lines at a break,
  ;; preserving indentation of the PVS code that follows.
  ;; A short substitution token can also be a suffix of a longer token.
  ;; Require a token boundary (no preceding DEL, the printer's prefix).
  (let ((notes (nreverse *pim-tex-notes*)))
    (when intro
      (let ((begin (pvs::get-pp-tex-keyword 'pvs::begin)))
        (setq spec (cl-ppcre:regex-replace (concatenate 'string "(?<!\\x7f)" begin) spec
                                           (concatenate 'string begin *pim-tex-separator*))))
      (push intro notes))
    (let* ((pattern (format nil "[ \\t\\n]*(?<!\\x7f)~a[ \\t\\n]*\\n" *pim-tex-separator*))
           (parts (cl-ppcre:split pattern spec)))
      (unless (= (length parts) (1+ (length notes)))
        (error "Unable to locate a TeX documentation boundary"))
      (write-string (pop parts))
      ;; Adjacent theory and first-declaration notes share one break.
      (loop while notes
            do (pim-tex-write-note
                (loop collect (pim-tex-fragment (pop notes))
                      while (equal (first parts) "") do (pop parts)))
               (write-string (pop parts))))))

(defmethod pvs::pp-tex* :around ((theory pvs::module))
  (let ((lines (pim-tex-source theory)))
    (unless lines (return-from pvs::pp-tex* (call-next-method)))
    (multiple-value-bind (intro blocks) (pim-tex-blocks theory lines)
      (if (or intro (plusp (hash-table-count blocks)))
          (let* ((*pim-tex-separator* (pvs::make-new-tex-string 2))
                 (*pim-tex-notes* nil)
                 (copy (pvs::copy theory
                                  :assuming (pim-tex-decorate (pvs::assuming theory) lines blocks)
                                  :theory (pim-tex-decorate (pvs::theory theory) lines blocks)))
                 (spec (with-output-to-string (*standard-output*) (call-next-method copy))))
            (pim-tex-interleave spec intro))
          (call-next-method)))))

(defun pim-tex-export (exporter reference)
  ;; GET-TEX-SUBSTITUTIONS resets the printer's special variables.  Keep
  ;; them local to this request, including all its imported theories.
  (let* ((*pim-tex-sources* (make-hash-table :test #'equal))
         (*pim-tex-preambles* nil)
         (pvs::*latex-files* nil)
         (pvs::*latex-substitutions* nil)
         (pvs::*latex-newcommands-list* nil)
         (pvs::*latex-id-length-list* nil)
         (pvs::*latex-id-macro-list* nil)
         (pvs::*latex-fun-sym-length-list* nil)
         (pvs::*latex-fun-sym-macro-list* nil)
         (pvs::*latex-keyword-list* nil)
         (pvs::*latex-keyword-length-list* nil)
         (pvs::*latex-id-strings* (make-hash-table :test #'eq))
         (pvs::*latex-keyword-strings* (make-hash-table :test #'eq))
         (pvs::*latex-funsym-strings* (make-hash-table :test #'eq))
         (pvs::*pvs-tex-substitution-hash* (make-hash-table :test #'equal))
         (main (funcall exporter reference)))
    (when main
      (when *pim-tex-preambles*
        (let* ((tex (uiop:read-file-string main))
               (pos (search "\\begin{document}" tex)))
          (unless pos (error "No document environment in ~a" main))
          (with-open-file (out main :direction :output :if-exists :supersede)
            (write-string tex out :end pos)
            (dolist (preamble (reverse *pim-tex-preambles*)) (write-line preamble out))
            (write-string tex out :start pos))))
      `(("main-file" . ,(namestring main))))))

(defrequest latex-theory (theoryref)
  "Export a checked theory with its saved @tex documentation."
  (pim-tex-export #'pvs::latex-theory theoryref))

(defrequest latex-importchain (theoryref)
  "Export a checked theory and its imports with their saved @tex documentation."
  (pim-tex-export #'pvs::latex-usingchain theoryref))

(defrequest latex-pvs-file (filename &optional content)
  "Export all theories with their saved @tex documentation. CONTENT replaces FILENAME."
  (when content
    (check-type content string)
    (with-open-file (out filename :direction :output :if-exists :supersede)
      (write-string content out)))
  (pim-tex-export #'pvs::latex-pvs-file filename))


(defrequest proof-overview (file)
  "List the checked theories of FILE, their source spans, and the current
status of every formula and TCC. Does not typecheck, run or save proofs."
  (pvs::with-pvs-file (name) file
    (let ((theories (pvs::get-theories name)))
      (unless (and theories (every #'pvs::typechecked? theories))
        (error "Typecheck ~a before requesting proof status" file))
      (map 'vector
           (lambda (theory)
             (let ((formulas (remove-if-not #'pvs::formula-decl? (pvs:all-decls theory))))
               (obj `(("id" . ,(string (pvs:id theory)))
                      ("place" . ,(pvs:place theory))
                      ("formulas" . ,(map 'vector #'pim-formula-status formulas))))))
           theories))))


(defrequest status-proof-theory (theory &optional unproved tccs-only)
  "Summarize proof status for a theory. Filter by unproved formulas or TCCs."
  (pim-reporting
    (pvs::status-proof-theory theory unproved tccs-only)))

(defrequest status-proofchain-theory (theory)
  "Report proof dependencies and completeness for a theory."
  (pim-reporting
    (pvs::status-proofchain-theory theory)))

(defrequest pvs-sizeof-proofs-theory (theory)
  "Count proof steps for a theory. Unrecorded proofs have zero steps."
  (pim-theory-sizes (list (pvs:get-typechecked-theory theory))))

(defrequest show-proofs-theory (theory)
  "Collect recorded proof scripts for a theory."
  (pim-reporting
    (pvs::show-proofs-theory theory)))

(defrequest display-proofs-theory (theory)
  "List stored proof alternatives and metadata for a theory."
  (pim-reporting
    (pvs::display-proofs-theory theory)))

(defrequest status-proof-pvs-file (file &optional unproved tccs-only)
  "Summarize proof status for a source file. Filter by unproved formulas or TCCs."
  (pim-reporting
    (pvs::status-proof-pvs-file file unproved tccs-only)))

(defrequest status-proofchain-pvs-file (file)
  "Report proof dependencies and completeness for a source file."
  (pim-reporting
    (pvs::status-proofchain-pvs-file file)))

(defrequest pvs-sizeof-proofs-pvs-file (file)
  "Count proof steps for a source file. Unrecorded proofs have zero steps."
  (pim-theory-sizes (pvs:typecheck-file file)))

(defrequest show-proofs-pvs-file (file)
  "Collect recorded proof scripts for a source file."
  (pim-reporting
    (pvs::show-proofs-pvs-file file)))

(defrequest display-proofs-pvs-file (file)
  "List stored proof alternatives and metadata for a source file."
  (pim-reporting
    (pvs::display-proofs-pvs-file file)))

(defrequest status-proof-importchain (theory &optional unproved tccs-only)
  "Summarize proof status for a theory and its imports. Filter by unproved formulas or TCCs."
  (pim-reporting
    (pvs::status-proof-importchain theory unproved tccs-only)))

(defrequest status-proofchain-importchain (theory)
  "Report proof dependencies and completeness for a theory and its imports."
  (pim-reporting
    (pvs::status-proofchain-importchain theory)))

(defrequest pvs-sizeof-proofs-importchain (theory)
  "Count proof steps for a theory and its imports. Unrecorded proofs have zero steps."
  (pim-theory-sizes (pim-local-imports theory)))

(defrequest show-proofs-importchain (theory)
  "Collect recorded proof scripts for a theory and its imports."
  (pim-reporting
    (pvs::show-proofs-importchain theory)))

(defrequest status-proof (file line &optional declaration)
  "Describe the status of the indicated formula."
  (pim-reporting
    (pvs::proof-status-at file declaration line "pvs")))

(defrequest status-proofchain (file line &optional declaration)
  "Report the proof dependencies of the indicated formula."
  (pim-reporting
    (pvs::proofchain-status-at file declaration line "pvs")))

(defrequest pvs-sizeof-proof (file line &optional declaration)
  "Report the size of the indicated proof."
  (let ((decl (pvs::formula-decl-to-prove file declaration line "pvs")))
    (unless decl (error "No formula at line ~d" line))
    (pim-sizes (list decl))))

(defrequest pvs-sizeof-proofs-proofchain (file line &optional declaration)
  "Report proof sizes along the dependency chain of a formula."
  (let ((decl (pvs::formula-decl-to-prove file declaration line "pvs")))
    (unless decl (error "No formula at line ~d" line))
    (pim-sizes (pvs::provable-formulas (pvs::get-proofchain decl)))))

(defrequest show-orphaned-proofs ()
  "Report proofs no longer associated with declarations in this workspace."
  (pim-reporting
    (pvs::show-orphaned-proofs)))

(defrequest show-proof-file (directory file)
  "Read the stored proofs of a source file in the specified workspace."
  (pim-reporting
    (pvs::show-proof-file directory file)))

(defrequest show-last-proof (&optional terse)
  "Report the last completed proof recorded by PVS, optionally in terse form."
  (pim-reporting
    (pvs::show-last-proof terse)))

;;; Replaying proofs and applying strategies

(defrequest prove-theory (theory &optional retry)
  "Replay recorded proofs for one theory. Set retry to include previously proved goals."
  (pim-require-idle)
  (pim-reporting
    (pvs::prove-theory theory retry nil nil)))

(defrequest prove-theories (theories &optional retry)
  "Replay recorded proofs for the listed theories. Set retry to include previously proved goals."
  (pim-require-idle)
  (pim-reporting
    (pvs::prove-pvs-theories theories retry nil)))

(defrequest prove-pvs-file (file &optional retry)
  "Replay recorded proofs for all theories in one file. Set retry to include previously proved goals."
  (pim-require-idle)
  (pim-reporting
    (pvs::prove-pvs-file file retry nil)))

(defrequest prove-importchain (theory &optional retry)
  "Replay recorded proofs for a theory and its local imports. Set retry to include previously proved goals."
  (pim-require-idle)
  (pim-reporting
    (pvs::prove-importchain theory retry nil nil)))

(defrequest prove-importchain-subtree (theory exclude &optional retry)
  "Replay recorded proofs for an import chain, skipping the excluded subtrees. Set retry to include previously proved goals."
  (pim-require-idle)
  (pim-reporting
    (pvs::prove-importchain theory retry exclude nil)))

(defrequest prove-proofchain (file line &optional retry)
  "Replay recorded proofs for dependencies of the formula at the given line. Set retry to include previously proved goals."
  (pim-require-idle)
  (pim-reporting
    (pvs::prove-proofchain file nil line "pvs" retry nil)))

(defrequest prove-theory-using-default-dp (theory &optional retry)
  "Replay recorded proofs for one theory using the default decision procedure. Set retry to include previously proved goals."
  (pim-require-idle)
  (pim-reporting
    (pvs::prove-theory theory retry nil t)))

(defrequest prove-theories-using-default-dp (theories &optional retry)
  "Replay recorded proofs for the listed theories using the default decision procedure. Set retry to include previously proved goals."
  (pim-require-idle)
  (pim-reporting
    (pvs::prove-pvs-theories theories retry t)))

(defrequest prove-pvs-file-using-default-dp (file &optional retry)
  "Replay recorded proofs for all theories in one file using the default decision procedure. Set retry to include previously proved goals."
  (pim-require-idle)
  (pim-reporting
    (pvs::prove-pvs-file file retry t)))

(defrequest prove-importchain-using-default-dp (theory &optional retry)
  "Replay recorded proofs for a theory and its local imports using the default decision procedure. Set retry to include previously proved goals."
  (pim-require-idle)
  (pim-reporting
    (pvs::prove-importchain theory retry nil t)))

(defrequest prove-importchain-subtree-using-default-dp (theory exclude &optional retry)
  "Replay recorded proofs for an import chain, skipping the excluded subtrees using the default decision procedure. Set retry to include previously proved goals."
  (pim-require-idle)
  (pim-reporting
    (pvs::prove-importchain theory retry exclude t)))

(defrequest prove-proofchain-using-default-dp (file line &optional retry)
  "Replay recorded proofs for dependencies of the formula at the given line using the default decision procedure. Set retry to include previously proved goals."
  (pim-require-idle)
  (pim-reporting
    (pvs::prove-proofchain file nil line "pvs" retry t)))

(defrequest reprove-tccs-theory (theory &optional also-proved)
  "Re-run TCC proofs for one theory, optionally including proved obligations."
  (pim-require-idle)
  (pim-reporting
    (pvs::reprove-tccs-theory theory also-proved)))

(defrequest prove-untried-theory (theory &optional strategy include-tccs)
  "Apply a strategy to formulas without a previous proof attempt in one theory. The default is (default-strategy)."
  (pim-require-idle)
  (pim-reporting
    (pvs::prove-untried-theory theory
      (pim-strategy strategy '(pvs::default-strategy)) include-tccs)))

(defrequest prove-formulas-theory (theory &optional strategy also-proved)
  "Apply a strategy to formulas in one theory. The default is (default-strategy)."
  (pim-require-idle)
  (pim-reporting
    (pvs::prove-formulas-theory theory
      (pim-strategy strategy '(pvs::default-strategy)) also-proved)))

(defrequest prove-tccs-theory (theory &optional strategy also-proved)
  "Apply a strategy to TCCs in one theory. The default is (tcc)."
  (pim-require-idle)
  (pim-reporting
    (pvs::prove-tccs-theory theory
      (pim-strategy strategy '(pvs::tcc)) also-proved)))

(defrequest reprove-tccs-pvs-file (file &optional also-proved)
  "Re-run TCC proofs for one source file, optionally including proved obligations."
  (pim-require-idle)
  (pim-reporting
    (pvs::reprove-tccs-pvs-file file also-proved)))

(defrequest prove-untried-pvs-file (file &optional strategy include-tccs)
  "Apply a strategy to formulas without a previous proof attempt in one source file. The default is (default-strategy)."
  (pim-require-idle)
  (pim-reporting
    (pvs::prove-untried-pvs-file file
      (pim-strategy strategy '(pvs::default-strategy)) include-tccs)))

(defrequest prove-formulas-pvs-file (file &optional strategy also-proved)
  "Apply a strategy to formulas in one source file. The default is (default-strategy)."
  (pim-require-idle)
  (pim-reporting
    (pvs::prove-formulas-pvs-file file
      (pim-strategy strategy '(pvs::default-strategy)) also-proved)))

(defrequest prove-tccs-pvs-file (file &optional strategy also-proved)
  "Apply a strategy to TCCs in one source file. The default is (tcc)."
  (pim-require-idle)
  (pim-reporting
    (pvs::prove-tccs-pvs-file file
      (pim-strategy strategy '(pvs::tcc)) also-proved)))

(defrequest reprove-tccs-importchain (theory &optional also-proved)
  "Re-run TCC proofs for the theory and its imports, optionally including proved obligations."
  (pim-require-idle)
  (pim-reporting
    (pvs::reprove-tccs-importchain theory also-proved)))

(defrequest prove-untried-importchain (theory &optional strategy include-tccs)
  "Apply a strategy to formulas without a previous proof attempt in the theory and its imports. The default is (default-strategy)."
  (pim-require-idle)
  (pim-reporting
    (pvs::prove-untried-importchain theory
      (pim-strategy strategy '(pvs::default-strategy)) include-tccs)))

(defrequest prove-formulas-importchain (theory &optional strategy also-proved)
  "Apply a strategy to formulas in the theory and its imports. The default is (default-strategy)."
  (pim-require-idle)
  (pim-reporting
    (pvs::prove-formulas-importchain theory
      (pim-strategy strategy '(pvs::default-strategy)) also-proved)))

(defrequest prove-tccs-importchain (theory &optional strategy also-proved)
  "Apply a strategy to TCCs in the theory and its imports. The default is (tcc)."
  (pim-require-idle)
  (pim-reporting
    (pvs::prove-tccs-importchain theory
      (pim-strategy strategy '(pvs::tcc)) also-proved)))

(defrequest prove-untried-importchain-subtree (theory exclude &optional strategy include-tccs)
  "Apply a strategy to formulas without a previous proof attempt in the import chain minus the excluded subtrees. The default is (default-strategy)."
  (pim-require-idle)
  (pim-reporting
    (pvs::prove-untried-importchain theory
      (pim-strategy strategy '(pvs::default-strategy)) include-tccs exclude)))

(defrequest prove-formulas-importchain-subtree (theory exclude &optional strategy also-proved)
  "Apply a strategy to formulas in the import chain minus the excluded subtrees. The default is (default-strategy)."
  (pim-require-idle)
  (pim-reporting
    (pvs::prove-formulas-importchain theory
      (pim-strategy strategy '(pvs::default-strategy)) also-proved exclude)))

(defrequest prove-tccs-importchain-subtree (theory exclude &optional strategy also-proved)
  "Apply a strategy to TCCs in the import chain minus the excluded subtrees. The default is (tcc)."
  (pim-require-idle)
  (pim-reporting
    (pvs::prove-tccs-importchain theory
      (pim-strategy strategy '(pvs::tcc)) also-proved exclude)))

;;; Interactive proof sessions

(defrequest prove (formula &optional rerun)
  "Start a proof session. Pass its id to proof-command, prover-status and inspection requests."
  (funcall (get-json-request-function "prove-formula") formula rerun))

(defrequest redo-proof (formula)
  "Start the prover and replay the stored proof for this formula."
  (funcall (get-json-request-function "prove-formula") formula t))

(defrequest prove-next-unproved-formula (file line &optional rerun)
  "Start the first unproved obligation at or after a source line."
  (let ((decl (pvs::formula-decl-to-prove file nil line "pvs" t)))
    (unless decl (error "No unproved formula at or after line ~d" line))
    (funcall (get-json-request-function "prove-formula")
             (pvs::make-formref decl) rerun)))

(defrequest refresh-proofstate (proof-id)
  "Return a waiting session state without advancing the prover."
  (pim-with-proof proof-id
    (pvs2json-ps pvs::*ps* nil proof-id "waiting")))

(defrequest proof-context (proof-id &optional node-id)
  "Describe the active branch and nearest siblings of a waiting proof.
Optionally include the sequent of one node in this snapshot."
  (pim-with-proof proof-id
    (let ((*package* (find-package :pvs))
          (*print-pretty* nil)
          (selected nil)
          (ancestors nil)
          (siblings nil))
      (labels ((node (ps status)
                 (let ((id (pvs:unique-ps-id ps))
                       (rule (pvs:wish-current-rule ps)))
                   (when (equal id node-id) (setq selected ps))
                   (obj `(("unique-ps-id" . ,id)
                          ("label" . ,(pvs:label ps))
                          ("status" . ,status)
                          ,@(when rule `(("rule" . ,(prin1-to-string rule))))))))
               (peers (states status)
                 (loop for ps in states collect (node ps status))))
        ;; A unary step below a split should not hide the other branches.
        ;; Use the same three queues as PVS's siblings command.
        (loop for parent = (pvs:parent-proofstate pvs::*ps*)
                then (pvs:parent-proofstate parent)
              while parent do
                (when (pvs:wish-current-rule parent)
                  (push (node parent "ancestor") ancestors))
                (unless siblings
                  (setq siblings
                        (append (peers (pvs::remaining-subgoals parent) "open")
                                (peers (pvs::pending-subgoals parent) "postponed")
                                (peers (pvs::done-subgoals parent) "proved")))))
        (let ((current (node pvs::*ps* "current")))
          (when (and node-id (not selected))
            (error "Node ~s is no longer in this proof context" node-id))
          (obj `(("current" . ,current)
                 ("ancestors" . ,(coerce ancestors 'vector))
                 ("siblings" . ,(coerce siblings 'vector))
                 ,@(when selected
                     `(("sequent" . ,(pvs2json-seq (pvs:current-goal selected)
                                                   (pvs:parent-proofstate selected))))))))))))

(defrequest ancestry (proof-id)
  "Print the current sequent and its ancestors."
  (pim-reporting
    (pim-with-proof proof-id
      (pvs::call-ancestry))))

(defrequest siblings (proof-id)
  "Report sibling subgoals at the current proof node."
  (pim-reporting
    (pim-with-proof proof-id
      (pvs::call-siblings))))

(defun pim-script-state (proof-id)
  ;; PROVER-STEP removes the worker on completion, retaining its final
  ;; proofstate on the session symbol. The formula's default proof may be
  ;; a different attempt. Never fall back to that proof or to *last-proof*.
  (let ((done (assoc proof-id pvs::*done-sessions* :test #'string=)))
    (if (null done)
        (pim-proof-state proof-id)
        (let* ((id (find-symbol (string (car done)) :pvs))
               (root (and id (get id :previous-proofstate))))
          (unless (typep root 'pvs:top-proofstate)
            (error "No retained proof tree for session ~s" proof-id))
          (case (pvs:status-flag root)
            (pvs::! root)
            ;; FINISH-PROOFSTATE marks the root QUIT. Collect the partial
            ;; justification from a shallow copy with an open root, leaving
            ;; the worker's final state and saved proofs untouched.
            (pvs::quit (pvs::copy root :status-flag 'pvs::?))
            (otherwise (error "Unavailable proof tree for session ~s" proof-id)))))))

;;; Ranges in checked source and in the exact strings returned by PVS.
;;; Keep the lexical environment (including implicit conversions, local
;;; variables and proof Skolems) by using the original typed objects.

(defun pim-covers-range-p (span range)
  (and span
       (or (< (aref span 0) (first range))
           (and (= (aref span 0) (first range)) (<= (aref span 1) (second range))))
       (or (> (aref span 2) (third range))
           (and (= (aref span 2) (third range)) (>= (aref span 3) (fourth range))))))

(defun pim-expression-definition (term)
  ;; A rendered name has coordinates in the printed formula. Use the
  ;; resolution of the original typed name for its source coordinates.
  (when (and (pvs::name-expr? term) (not (pvs::simple-decl? term)))
    (let* ((resolution (pvs::resolution term))
           (decl (and resolution (pvs::declaration resolution)))
           (theory (and (pvs::declaration? decl) (pvs:place decl) (pvs:module decl))))
      (when (and theory (or (pvs::from-prelude? theory) (pvs::filename theory)))
        (obj (pvs::json-decl-list decl (pvs::ptype-of decl) theory))))))

(defun pim-expression-info (term span range)
  (when (pim-covers-range-p span range)
    (let ((type (cond ((typep term 'pvs::formula-decl)
                       (when (pvs:definition term) (pvs::type (pvs:definition term))))
                      ((typep term '(or pvs::expr pvs::typed-declaration pvs::simple-decl))
                       (pvs::type term)))))
      (when (and type (not (pvs::arg-tuple-expr? term)))
        ;; A binding is also a name-expr. Its place can include the
        ;; annotation, so restrict the match to the defining identifier.
        (let* ((name (when (typep term '(or pvs::declaration pvs::simple-decl))
                       (and (pvs:id term) (string (pvs:id term)))))
               (place (if name
                          (vector (aref span 0) (aref span 1) (aref span 0)
                                  (+ (aref span 1) (length name)))
                          span)))
          (when (pim-covers-range-p place range)
            ;; Some generated declarations have no printable signature.
            ;; An unavailable link must not hide a checked type.
            (let ((definition (ignore-errors (pim-expression-definition term))))
              (obj `(("expression" . ,(or name (pvs:str term)))
                     ("type" . ,(pvs:str type))
                     ("place" . ,place)
                     ,@(when definition `(("definition" . ,definition))))))))))))

(defun pim-source-type (file range)
  ;; Search only the saved, checked declaration. A read during a proof
  ;; must never trigger a recheck or enter an interactive debugger.
  (pvs::with-pvs-file (name) file
    (let* ((theory (find-if (lambda (th) (pim-covers-range-p (pvs:place th) range))
                            (pvs::get-theories name)))
           (decl (and theory
                      (find-if (lambda (d)
                                 (and (not (pvs::generated-by d))
                                      (pim-covers-range-p (pvs:place d) range)))
                               (pvs:all-decls theory)))))
      (when decl
        (let ((pvs::*parsing-or-unparsing* t)
              (pvs::*mapobject-cache* (make-hash-table :test #'eq))
              (matches nil))
          (pvs::mapobject
           (lambda (node)
             (when (and (typep node 'pvs::syntax)
                        (pim-covers-range-p (pvs:place node) range))
               (push node matches))
             nil)
           decl)
          (loop for node in matches
                thereis (pim-expression-info node (pvs:place node) range)))))))

(defun pim-view-type (view range)
  ;; Work from the innermost printed subterm out. Synthetic argument
  ;; tuples and implicit nodes may share their parent's coordinates.
  (when (and view (pim-covers-range-p (pvs::vnode-place view) range))
    (or (loop for child in (pvs::vnode-children view)
              thereis (pim-view-type child range))
        (pim-expression-info (pvs::vnode-term view) (pvs::vnode-place view) range))))

(defun pim-sequent-type (proof-id node-id number hidden rendered range)
  (pim-with-proof-state (pim-script-state proof-id)
    (labels ((locate (ps)
               (if (equal (pvs:unique-ps-id ps) node-id) ps
                   (some #'locate (pvs::all-subgoals ps)))))
      (let* ((state (or (and (equal (pvs:unique-ps-id pvs::*ps*) node-id) pvs::*ps*)
                        (locate pvs::*top-proofstate*)
                        (error "No retained proof node ~s" node-id)))
             (goal (pvs:current-goal state))
             (forms (if hidden (pvs:hidden-s-forms goal) (pvs:s-forms goal)))
             (side (if (minusp number) (pvs:neg-s-forms* forms) (pvs:pos-s-forms* forms)))
             (formula (nth (1- (abs number)) side))
             (view (and formula (pvs:view formula))))
        ;; Undo can reuse a node id. Never look up a span in a different
        ;; formula from the one the client actually rendered.
        (unless (and view (equal rendered (first view)))
          (error "Sequent formula is no longer available"))
        (pim-view-type (second view) range)))))

(defrequest expression-type (kind reference place &optional node-id formula-number rendered)
  "Type of the smallest checked expression spanning a half-open range in
source, a TCC definition, or a visible or hidden proof formula.
For a resolved name with source coordinates, also return its declaration."
  (unless (and (listp place) (= (length place) 4)
               (every (lambda (n) (and (integerp n) (not (minusp n)))) place)
               (plusp (first place))
               (or (< (first place) (third place))
                   (and (= (first place) (third place)) (< (second place) (fourth place)))))
    (error "Expected a nonempty half-open span"))
  (let ((*read-eval* nil) (*package* (find-package :pvs)))
    (cond ((member kind '("sequent" "hidden") :test #'equal)
           (unless (and (stringp node-id) (integerp formula-number)
                        (not (zerop formula-number)) (stringp rendered))
             (error "Expected a node id, signed formula number and displayed formula"))
           (pim-sequent-type reference node-id formula-number (equal kind "hidden")
                             rendered place))
          ((or node-id formula-number rendered) (error "Unexpected proof arguments"))
          ((equal kind "source") (pim-source-type reference place))
          ((equal kind "tcc")
           (let ((decl (pvs:get-formula-decl reference)))
             (unless (pvs::tcc-decl? decl) (error "Unknown obligation ~a" reference))
             (let ((term (pvs:definition decl)))
               (pim-view-type (pvs::pp-view term (pvs:str term)) place))))
          (t (error "Unknown expression source ~s" kind)))))


(defrequest show-current-proof (proof-id)
  "Render the partial or completed script belonging to this proof session."
  (pim-reporting
    (pim-with-proof-state (pim-script-state proof-id)
      (pvs::call-show-proof))))

(defrequest show-hidden-formulas (proof-id)
  "List the formulas hidden from the active sequent."
  (pim-reporting
    (pim-with-proof proof-id
      (pvs::call-show-hidden))))

(defrequest show-expanded-sequent (proof-id &optional all)
  "Render the current sequent with qualified names."
  (pim-reporting
    (pim-with-proof proof-id
      (pvs::show-expanded-sequent all))))

(defrequest show-auto-rewrites (proof-id)
  "Report active automatic rewrites."
  (pim-reporting
    (pim-with-proof proof-id
      (pvs::show-auto-rewrites))))

(defrequest show-skolem-constants (proof-id)
  "List the Skolem constants introduced in this proof."
  (pim-reporting
    (pim-with-proof proof-id
      (pvs::show-skolem-constants))))

(defrequest explain-tcc (proof-id)
  "Explain the type-correctness obligation currently being proved."
  (pim-reporting
    (pim-with-proof proof-id
      (pvs::call-explain-tcc))))

(defrequest lemma-histogram-matches (proof-id)
  "Find candidate lemmas by matching the current goal."
  (pim-reporting
    (pim-with-proof proof-id
      (pvs::lemma-histogram-matches))))

(defrequest undo-branch (proof-id)
  "Undo the steps taken since entering this branch. Return the current state if already at its start."
  (let* ((ps (pim-proof-state proof-id))
         (steps (loop for node = (pvs:parent-proofstate ps)
                         then (pvs:parent-proofstate node)
                      while (and node (equal (pvs:label node) (pvs:label ps)))
                      count t)))
    (if (plusp steps)
        (funcall (get-json-request-function "proof-command")
                 proof-id (format nil "(undo ~d)" steps))
        (pvs2json-ps ps nil proof-id "waiting"))))

(defrequest help-pvs-prover (&optional command)
  "Show available prover commands or the detailed help for one command."
  (pim-reporting
    (pvs::help-prover command)))

(defrequest help-pvs-prover-command (command)
  "Return the reference for a single prover command."
  (funcall (get-json-request-function "proof-help") command))

(defrequest help-pvs-prover-strategy (strategy-name)
  "Look up and display the definition of a strategy."
  (pim-reporting
    (pvs::show-strategy strategy-name)))

(defrequest load-pvs-strategies ()
  "Read strategy files from trusted PVS and workspace locations."
  (pim-require-idle)
  (pim-reporting
    (pvs::read-strategies-files)))

;;; Proof scripts, ProofLite and proof history

(defrequest install-proof (formula script)
  "Validate and install a proof script, preserving earlier alternatives. Return the selected proof id."
  (pim-require-idle)
  (pim-install-proof formula script))

(defrequest remove-proof (file line)
  "Remove the proof associated with the formula at a source line."
  (pim-require-idle)
  (pim-reporting
    (let* ((decl (pvs::formula-decl-to-prove file nil line "pvs"))
           (pvs::*current-context* (and decl (pvs::context (pvs:module decl)))))
      (pvs::remove-proof-at file nil line "pvs"))))

(defrequest display-proofs-formula (formula)
  "List proof alternatives, script trees, dates, descriptions and default selection."
  (funcall (get-json-request-function "all-proofs-of-formula") formula))

(defrequest install-pvs-proof-file (file)
  "Reload proof data from the .prf file corresponding to this PVS source."
  (pim-require-idle)
  (pim-reporting
    (pvs::install-pvs-proof-file file)))

(defrequest expand-strategy-steps (proof-file strategy-file)
  "Expand strategy steps using a .prf file and its .sprf companion."
  (pim-require-idle)
  (pim-reporting
    (pvs::expand-strategy-steps proof-file strategy-file)))

(defrequest restore-strategy-steps (proof-file strategy-file)
  "Restore strategy steps using a .prf file and its .sprf companion."
  (pim-require-idle)
  (pim-reporting
    (pvs::restore-strategy-steps proof-file strategy-file)))

(defrequest install-prooflite-script (file theory-name line)
  "Read a ProofLite script at a source line. Preserve existing proofs."
  (pim-require-idle)
  (pim-reporting
    (pvs::install-prooflite-scripts file theory-name line nil)))

(defrequest install-prooflite-scripts-theory (file theory-name &optional prl-file)
  "Install ProofLite scripts from a theory, optionally loading an external .prl file first. Preserve existing proofs."
  (pim-require-idle)
  (pim-reporting
    (when prl-file
      (pvs::install-prooflite-scripts-from-prl-file theory-name prl-file nil))
    (pvs::install-prooflite-scripts file theory-name 0 nil)))

(defrequest install-prooflite-script! (file theory-name line)
  "Read a ProofLite script at a source line. Replace existing proofs."
  (pim-require-idle)
  (pim-reporting
    (pvs::install-prooflite-scripts file theory-name line t)))

(defrequest install-prooflite-scripts-theory! (file theory-name &optional prl-file)
  "Install ProofLite scripts from a theory, optionally loading an external .prl file first. Replace existing proofs."
  (pim-require-idle)
  (pim-reporting
    (when prl-file
      (pvs::install-prooflite-scripts-from-prl-file theory-name prl-file t))
    (pvs::install-prooflite-scripts file theory-name 0 t)))

(defrequest display-prooflite-script (formula)
  "Translate a recorded proof into a ProofLite script."
  (with-output-to-string (out)
    (pvs::write-prooflite-script (pvs:get-formula-decl formula) out)))

(defrequest write-prooflite-scripts-to-file (theory)
  "Write all ProofLite scripts for a theory on the server."
  (pim-reporting
    (pvs::write-all-prooflite-scripts-to-file theory)))

(defrequest list-enabled-oracles ()
  "List enabled external proof oracles."
  (coerce (pvs::extra-list-oracle-names t) 'vector))

(defrequest list-disabled-oracles ()
  "List disabled external proof oracles."
  (coerce (pvs::extra-list-oracle-names nil) 'vector))

(defrequest enable-oracle (oracle)
  "Enable the named external oracle. Return enabled oracles."
  (pim-require-idle)
  (pvs::extra-enable-oracle oracle)
  (coerce (pvs::extra-list-oracle-names t) 'vector))

(defrequest disable-oracle (oracle)
  "Disable the named external oracle. Return enabled oracles."
  (pim-require-idle)
  (pvs::extra-disable-oracles oracle)
  (coerce (pvs::extra-list-oracle-names t) 'vector))

(defrequest disable-all-oracles ()
  "Disable all external oracles. Return enabled oracles."
  (pim-require-idle)
  (pvs::extra-disable-all-oracles)
  (coerce (pvs::extra-list-oracle-names t) 'vector))

;;; PVSio and semantic attachments

(defrequest pvsio (theory)
  "Open a PVSio evaluation session in the theory context. Use its id with pvsio-eval."
  (funcall (get-json-request-function "pvsio-start") theory))

(defrequest pvs-ground-evaluator (theory)
  "Open a PVSio evaluation session in the theory context. Use its id with pvsio-eval."
  (funcall (get-json-request-function "pvsio-start") theory))

(defrequest pvsio-version ()
  "Return the installed PVSio version."
  (princ-to-string pvs::*pvsio-version*))

(defrequest load-pvs-attachments (&optional force)
  "Load trusted semantic attachments, optionally forcing a reload."
  (pim-require-idle)
  (pim-reporting
    (pvs::load-pvs-attachments force)))

(defrequest list-pvs-attachments ()
  "List the available semantic attachments."
  (pvs::list-pvs-attachments-str))

(defrequest help-pvs-attachment (identifier)
  "Describe one semantic attachment."
  (pvs::help-attachment-str identifier))

(defrequest help-pvs-theory-attachments (theory)
  "Describe semantic attachments defined in a theory."
  (pvs::help-theory-attachments-str theory))

;;; Server settings

(defrequest pvs-set-quit-prompt-behavior (behavior)
  "Set global prompting behavior for quit operations."
  (pvs::pvs-set-prompt-behavior :quit
    (pim-check-keyword behavior '(:ask :dont-ask :noquestions)))
  behavior)

(defrequest pvs-set-proof-prompt-behavior (behavior)
  "Set global prompting behavior for proof operations."
  (pvs::pvs-set-prompt-behavior :proof
    (pim-check-keyword behavior '(:ask :dont-ask :noquestions)))
  behavior)

(defrequest pvs-set-undo-prompt-behavior (behavior)
  "Set global prompting behavior for undo operations."
  (pvs::pvs-set-prompt-behavior :undo
    (pim-check-keyword behavior '(:ask :dont-ask :noquestions)))
  behavior)

(defrequest pvs-set-all-prompt-behavior (behavior)
  "Set global prompting behavior for all proof operations."
  (pvs::pvs-set-prompt-behavior :all
    (pim-check-keyword behavior '(:ask :dont-ask :noquestions)))
  behavior)

(defrequest pvs-do-write-bin-files ()
  "Enable writing binary caches."
  (setf pvs::*dont-write-object-files* nil)
  (pim-bool t))

(defrequest pvs-dont-write-bin-files ()
  "Disable writing binary caches."
  (setf pvs::*dont-write-object-files* t)
  (pim-bool nil))

(defrequest show-proof-backup-number ()
  "Return the number of proof backups PVS retains."
  pvs::*number-of-proof-backups*)

(defrequest pvs-set-linelength (value)
  "Set the default line width for pretty-printing and return the new setting."
  (check-type value (integer 1 *))
  (setf pvs::*default-char-width* value))

(defrequest latex-set-linelength (value)
  "Set the LaTeX line width and return the new setting."
  (check-type value (integer 1 *))
  (setf pvs::*latex-linelength* value))

(defrequest set-proof-backup-number (value)
  "Set the number of proof file backups and return the new setting."
  (check-type value (integer 0 *))
  (setf pvs::*number-of-proof-backups* value))

(defrequest pvs-set-proof-default-description (value)
  "Set the default description for new proofs and return the new setting."
  (check-type value string)
  (setf pvs::*default-proof-description* value))

(defrequest dump-sequents (value)
  "Set the option to dump unproved sequents to disk and return the new setting."
  (check-type value boolean)
  (setf pvs::*dump-sequents-to-file* value)
  (pim-bool value))

(defrequest pvs-set-proof-parens (value)
  "Set the option to show extra parentheses in proofs and return the new setting."
  (check-type value boolean)
  (setf pvs::*show-parens-in-proof* value)
  (pim-bool value))

(defrequest set-print-lines (value)
  "Set the prover print lines and return the new setting."
  (check-type value (or null (integer 0 *)))
  (setf pvs::*prover-print-lines* value))

(defrequest set-print-right-margin (value)
  "Set the prover print right-margin and return the new setting."
  (check-type value (or null (integer 0 *)))
  (setf pvs::*prover-print-right-margin* value))

(defrequest set-print-depth (value)
  "Set the prover print depth and return the new setting."
  (check-type value (or null (integer 0 *)))
  (setf pvs::*prover-print-depth* value))

(defrequest set-print-length (value)
  "Set the prover print length and return the new setting."
  (check-type value (or null (integer 0 *)))
  (setf pvs::*prover-print-length* value))

(defrequest set-rewrite-depth (value)
  "Set the rewrite print depth and return the new setting."
  (check-type value (or null (integer 0 *)))
  (setf pvs::*rewrite-print-depth* value))

(defrequest set-rewrite-length (value)
  "Set the rewrite print length and return the new setting."
  (check-type value (or null (integer 0 *)))
  (setf pvs::*rewrite-print-length* value))

(defrequest pvs-set-prettyprint-case (style)
  "Select the spelling and case of printed PVS keywords."
  (setf pvs::*ppcase* (pim-check-keyword style '(:unicode :short :lower :upper :nil)))
  style)

(defrequest toggle-proof-prettyprinting ()
  "Toggle pretty-printing of proof scripts."
  (pim-reporting
    (pvs::toggle-proof-prettyprinting)))

(defrequest set-decision-procedure (name)
  "Select a decision procedure for subsequent proofs. Requires all sessions to be idle."
  (pim-require-idle)
  (pim-reporting
    (let ((dp (find name pvs::*decision-procedures* :test #'string-equal)))
      (unless dp (error "Unknown decision procedure ~a" name))
      (pvs::set-decision-procedure dp))))

;;; Theory dependencies, import and archive

(defrequest current-libraries ()
  "List workspace paths currently loaded by PVS."
  (coerce (pim-library-dirs) 'vector))

(defrequest library-files ()
  "List known source files across loaded libraries."
  (pim-library-files))

(defrequest library-theories ()
  "List known theories across loaded libraries with their source paths."
  (coerce
    (loop for ws in pvs::*all-workspace-sessions*
          append (loop for th being each hash-value of (pvs::pvs-theories ws)
                       when (and (pvs::datatype-or-module? th) (pvs::filename th))
                         collect (obj `(("id" . ,(string (pvs:id th)))
                                        ("file" . ,(namestring (pim-theory-file th)))))))
    'vector))

(defrequest theory-hierarchy (theory &optional include-libraries)
  "Return the import graph as an adjacency list. Include prelude and library imports only when requested."
  (let ((seen (make-hash-table)) (nodes nil))
    (labels ((visit (th)
               (unless (gethash th seen)
                 (setf (gethash th seen) t)
                 (let ((dependencies
                         (loop for mod in (pvs::get-immediate-usings th)
                               for dep = (pvs::get-theory mod)
                               when (and dep
                                         (or include-libraries
                                             (not (or (pvs::from-prelude? dep)
                                                      (pvs::lib-datatype-or-theory? dep)))))
                               collect dep)))
                   (push (obj `(("theory" . ,(string (pvs:id th)))
                                ("imports" . ,(map 'vector
                                                 (lambda (d) (string (pvs:id d)))
                                                 dependencies))))
                         nodes)
                   (mapc #'visit dependencies)))))
      (visit (pvs:get-typechecked-theory theory)))
    (coerce (nreverse nodes) 'vector)))

(defrequest import-pvs-file (file destination)
  "Copy a PVS source and its sibling proof file into this workspace under a new stem. Refuse to overwrite either file."
  (pim-require-idle)
  (unless (and (plusp (length destination))
               (every (lambda (ch) (or (alphanumericp ch) (find ch "_-"))) destination))
    (error "Expected a bare destination file stem"))
  (let* ((source (pim-spec file))
         (proof (make-pathname :type "prf" :defaults source))
         (copies (loop for path in (if (probe-file proof) (list source proof) (list source))
                       for target = (make-pathname :name destination
                                                   :type (pathname-type path)
                                                   :defaults *default-pathname-defaults*)
                       when (probe-file target) do (error "File already exists: ~a" target)
                       collect (cons path target))))
    (map 'vector
         (lambda (pair)
           (with-open-file (in (car pair) :element-type '(unsigned-byte 8))
             (with-open-file (out (cdr pair) :element-type '(unsigned-byte 8)
                                            :direction :output :if-exists :error)
               (uiop:copy-stream-to-stream in out :element-type '(unsigned-byte 8))))
           (namestring (cdr pair)))
         copies)))

(defrequest tar-pvs-workspace (confirm)
  "Archive this workspace beside its directory as a new .tgz, excluding binary caches. Requires tar and explicit confirmation."
  (unless (eq confirm t) (error "Explicit confirmation required"))
  (let* ((dir (truename *default-pathname-defaults*))
         (name (car (last (pathname-directory dir))))
         (parent (uiop:pathname-parent-directory-pathname dir)))
    (unless (stringp name) (error "Expected a workspace below the filesystem root"))
    (let ((archive (merge-pathnames (make-pathname :name name :type "tgz") parent)))
      (when (probe-file archive) (error "Archive already exists: ~a" archive))
      (uiop:run-program (list "tar" "-czf" (namestring archive)
                              "--exclude=*.bin" "--exclude=pvsbin"
                              "-C" (namestring parent) "--" name))
      (namestring archive))))

;;; Proof alternatives and stepping

(defrequest collect-strategy-names (&optional include-helpers)
  "Reload trusted strategies and list available rules, strategies and steps. Optionally include helper strategies."
  (coerce (pvs::collect-strategy-names include-helpers) 'vector))

(defrequest proofs-rename (formula proof-id new-id)
  "Change the identifier of a stored proof alternative. Save and return the updated proof."
  (pim-require-idle)
  (let* ((decl (pvs:get-formula-decl formula))
         (proof (find proof-id (pvs:proofs decl) :key #'pvs:id :test #'string=)))
    (unless proof (error "Unknown saved proof ~a" proof-id))
    (when (find new-id (pvs:proofs decl) :key #'pvs:id :test #'string=)
      (error "Proof id ~a already exists" new-id))
    (setf (pvs:id proof) new-id)
    (pvs:save-all-proofs (pvs:module decl))
    (pvs2alist-proof proof (pvs:default-proof decl))))

(defrequest proofs-change-description (formula proof-id description)
  "Update the description of a stored proof alternative. Save and return the updated proof."
  (pim-require-idle)
  (let* ((decl (pvs:get-formula-decl formula))
         (proof (find proof-id (pvs:proofs decl) :key #'pvs:id :test #'string=)))
    (unless proof (error "Unknown saved proof ~a" proof-id))
    (setf (pvs:description proof) description)
    (pvs:save-all-proofs (pvs:module decl))
    (pvs2alist-proof proof (pvs:default-proof decl))))

(defrequest step-proof (formula)
  "Open a proof without replaying it. Return both its saved script and the initial state so clients can step with proof-command."
  (let* ((decl (pvs:get-formula-decl formula))
         (script (when (pvs:default-proof decl) (pvs:get-proof-script formula)))
         (states (funcall (get-json-request-function "prove-formula") formula)))
    (obj `(("script" . ,script) ("states" . ,states)))))

(defrequest install-and-step-proof (formula script)
  "Install the supplied proof and open a session at its initial step."
  (pim-require-idle)
  (pim-install-proof formula script)
  (funcall (get-json-request-function "step-proof") formula))

;;; Installed documentation and patches

(defrequest help-pvs-language ()
  "Read the installed PVS language summary."
  (uiop:read-file-string (merge-pathnames "lib/pvs-language.help" pvs::*pvs-path*)))

(defrequest help-pvs-unicode ()
  "Read the installed PVS Unicode operator reference."
  (uiop:read-file-string (merge-pathnames "lib/pvs-unicode.help" pvs::*pvs-path*)))

(defrequest help-pvs-bnf ()
  "Read the installed PVS language grammar."
  (uiop:read-file-string (merge-pathnames "lib/pvs.bnf" pvs::*pvs-path*)))

(defrequest pvs-release-notes ()
  "Read the installed PVS release notes in Texinfo source format."
  (uiop:read-file-string (merge-pathnames "doc/release-notes/pvs-release-notes.texi" pvs::*pvs-path*)))

(defrequest download-pvs-patches (confirm)
  "Download patches from the configured PVS patch site. Requires explicit confirmation and wget. Review the files before loading them."
  (pim-require-idle)
  (pim-reporting
    (unless (eq confirm t) (error "Explicit confirmation required"))
    (pvs::download-pvs-patches)))
