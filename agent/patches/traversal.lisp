(in-package :pvs)
;;; Native AST traversal and substitution share process-global scratch tables.
;;; Bind a table per call so concurrent and nested traversals are independent.
(agent-remember-original 'mapobject)
(agent-remember-original 'gensubst)

(defun mapobject (fn obj)
  (let ((*mapobject-cache* (make-hash-table :test #'eq :size 37)))
    (funcall (agent-original 'mapobject) fn obj)))

(defun gensubst (obj substfn testfn)
  (let ((*gensubst-cache* (make-hash-table :test #'eq)))
    (funcall (agent-original 'gensubst) obj substfn testfn)))
