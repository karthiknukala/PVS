# PVS JSON-RPC

[The schema](pvs-jsonrpc.schema.json) describes one JSON-RPC 2.0 message per
WebSocket frame. It is a self-contained JSON Schema Draft 2020-12 document.
It needs no schema downloads or editor runtime. The
[server patch](../pvs-json-methods-patch.lisp) registers ordinary PVS
`defrequest` handlers in `pvs-jsonrpc`.

## Start the server

Run the following from a built PVS checkout. To start in a different source
directory, set `root` first and change directory before invoking PVS.

```sh
root="$PWD"
"$root/pvs" -raw -q -L "$root/emacs/pim/json/pvs-json-methods-patch.lisp" -port 37671
```

Connect to the loopback address printed by PVS, for example
`ws://127.0.0.1:37671/`. The server may choose the next free port.
`-q` suppresses personal initialization. Load the patch after the standard
JSON methods, before accepting requests. No change to the PVS build is
required. Restart without `-L` to return to the stock registry.

The reference image here is PVS 8.1 on SBCL. The registry contained 41
methods before this patch, including `generate-random-instances` and
`generate-test-cases` from the loaded extensions. The patch adds 199 names,
corrects two existing handlers and extends the three specification LaTeX
exports. Some builds have a different set of extensions. Start each
connection by discovering the actual capabilities.

```json
{"jsonrpc":"2.0","id":1,"method":"list-methods","params":[]}
```

```json
{"jsonrpc":"2.0","id":2,"method":"help","params":["typecheck"]}
```

Use this server only with trusted clients and workspaces. The native `lisp`
method and PVSio Lisp evaluation can run arbitrary code. Strategies, library
loading, patches, proof files and attachments may also execute code.
Keep the endpoint private. Treat server paths and suggested filenames as data.
The example requests in the schema illustrate syntax. **Do not replay the
catalog**. It includes deletion, proof replacement, global settings, code
generation and package maintenance.

## Find a contract

Choose a JSON Pointer within `pvs-jsonrpc.schema.json`. Resolve references
against the complete document. All wire names in the schema use their
canonical case.

| Pointer | Validates |
| --- | --- |
| `#` | One request, notification, reply or server event |
| `#/$defs/Request` | A client call with an id |
| `#/$defs/Notification` | A client call without an id |
| `#/$defs/typecheck` | One named call, including its positional arguments |
| `#/$defs/typecheck/$defs/result` | Only its successful result value |
| `#/$defs/typecheck/$defs/reply` | The complete success or error envelope for that method |
| `#/$defs/ServerEvent` | Progress or a server prompt |
| `#/$defs/Exchange` | A local pair `{"request":…,"response":…}` checked for method and result compatibility |

Substitute any registered method name for `typecheck`. Each entry has a
description, an example, `x-group`, `x-source`, the parameter schema and the
two reply definitions. The parameter order is the order of `prefixItems`.
Each item has a title and documentation. `minItems` gives the required
prefix. `maxItems` includes all optional positions. For no arguments the
array is empty or omitted. Omit trailing optional arguments. Supply `null`
in an interior position only when the corresponding item allows it.

For example, inspect the complete contract for one method with

```sh
jq '."$defs"["prove-untried-importchain-subtree"]' pvs-jsonrpc.schema.json
```

To list the methods grouped by task, including their ordered argument names,
run

```sh
jq -r '."$defs" | to_entries[] | select(.value["x-source"]) |
  [.value["x-group"], .key,
   ([.value.properties.params.prefixItems[]?.title] | join(", ")),
   .value.description] | @tsv' pvs-jsonrpc.schema.json | sort
```

The server accepts positional arrays. Named parameters, JSON-RPC batches,
and `id: null` on client requests are outside this profile. The native
dispatcher has limited parameter checking. Validate before sending.
A notification produces no success reply. Use requests for all operations
that return data or change state.

The reply carries an id and no method name. Store the originating method
under each outstanding id. Match ids **in client code**, then validate
against that method's reply schema. The root schema alone cannot distinguish,
for example, a proof script string from a directory string. `Exchange` is
a validation convenience, never a message to transmit. JSON Schema cannot
assert that the request and response ids are equal.

## Documented LaTeX exports

The patch extends `latex-theory`, `latex-pvs-file` and `latex-importchain`
without changing their parameters or `main-file` result. They render saved
documentation between blocks of PVS output. The client can open the
returned path under `pvstex/`. No compiler runs during export. Use
`typecheck` on the saved revision before exporting. If two writes have
the same whole-second file timestamp, `[path, null, true]` forces PVS
to refresh its source positions without sending replacement text.

A block begins with `% @tex theory` on the line after the theory's `BEGIN`
or `% @tex declaration` immediately above a declaration. Each line of
LaTeX starts with `% | `. Use `% |` for a blank line. Terminate with
`% @endtex`. The [Presentation example](../../README.md#presentation)
shows both kinds of block together. Regular comments and incomplete
blocks are ignored. A standalone document contributes its preamble to
the main file and its body to the annotated location. Treat all TeX
from these sources and their imports as executable input when compiling.

## Source outline

After typechecking a saved file, use `source-outline` to locate theories
and declarations on that same revision. For example, `x, y: VAR nat` has
one row with label `x, y`. Match by span because names can be overloaded.
The result includes imports and assumptions and excludes generated TCCs.
Positions use one-based lines and zero-based character columns.

```json
{"jsonrpc":"2.0","id":20,"method":"source-outline","params":["test.pvs"]}
```

## A source and proof session

Suppose the current workspace contains `test.pvs` with this text.

```pvs
sample: THEORY
BEGIN
  double(x: nat): nat = x + x
  alpha: LEMMA FORALL (x: nat): double(x) = x + x
END sample
```

Send each line below as a separate message. Wait for its final reply before
sending a dependent request.

```json
{"jsonrpc":"2.0","id":3,"method":"typecheck","params":["test.pvs"]}
{"jsonrpc":"2.0","id":4,"method":"show-declaration","params":["test.pvs",[4,34]]}
{"jsonrpc":"2.0","id":5,"method":"prove","params":["test.pvs#sample#alpha"]}
```

During typechecking a progress event can precede the final reply.

```json
{"jsonrpc":"2.0","id":3,"method":"pvsMessage","message":"Typechecking test"}
```

Dispatch packets with a `method` first. A progress id can equal the pending
request id. Keep waiting for `result` or `error`. Code `1` carries a PVS
diagnostic with `error_string` and optional `file_name` and `place`. The
current server also uses `-32700` for Lisp and dispatch errors. An error
with a null id cannot reliably be assigned to one concurrent request.
The stock `yes_no` event uses `timemoutp` on the wire. Callback reply
handling is incomplete. The six legacy names from `list-client-methods`
are capability labels. They do not define six additional client requests.

The last state in the `prove` result supplies the native proof id. If that
id was `alpha-0`, subsequent calls could be

```json
{"jsonrpc":"2.0","id":6,"method":"refresh-proofstate","params":["alpha-0"]}
{"jsonrpc":"2.0","id":7,"method":"proof-command","params":["alpha-0","(skosimp*)"]}
{"jsonrpc":"2.0","id":8,"method":"prover-status","params":["alpha-0"]}
```

Only send another proof command when the session remains active. For
example, `["alpha-0","(quit)"]` closes an unfinished proof. Never derive
a session id from a formula name. An RPC id, a proof session id, a proof
node id and a stored proof alternative id have separate lifetimes.

- `prove-formula` and `prove` start a worker. `redo-proof` asks it to
  replay the selected proof. `step-proof` returns the saved text and
  initial states for client-controlled stepping.
- `proof-command` takes one complete prover form. Use it for rules such
  as `(grind)`, `(split)`, `(undo)`, `(postpone)` and local strategies.
  Use `collect-strategy-names` and `proof-help` for discovery.
- Serialize commands within a worker. Independent proof sessions can
  coexist. Inspect a waiting worker with its id, for example via `ancestry`,
  `siblings` or `refresh-proofstate`. Inspection of
  a busy or finished session can return an error. State markers such as
  `"!"` are proof-tree data. Query `prover-status` for worker lifecycle.
- `proof-context` takes `[proof-id]` and returns the current node, its
  rule-bearing ancestors and the other branches at the nearest split.
  It follows the live tree through undo and postponement. For example,
  `["alpha-0", "alpha.2-0"]` also returns the sequent of that node, including
  hidden formulas. Use the `unique-ps-id` from the latest snapshot. Node ids
  can be reused after a step. A missing node returns an error. Neither form
  advances the worker.
- `show-current-proof` takes `[proof-id]` and returns that attempt's Lisp
  script in `documents[0].text`. It works while waiting and after completion
  or quit if PVS retains the final tree. Unfinished branches contain
  `(POSTPONE)`. Two sessions for the same declaration can have different
  scripts. Keep the result if it must survive a server restart. Busy or
  unknown sessions and missing snapshots return an error. This operation
  leaves the saved proofs unchanged.
- `all-proofs-of-formula` returns saved alternatives. Use `proof-script`
  for the formula's saved default script. `install-proof` validates the tree, selects a matching
  or new alternative and saves workspace proofs. `mark-proof-as-default`
  and `delete-proof-of-formula` operate on saved ids. Persist those changes
  with `save-all-proofs` and query the alternatives again.
- `pvsio-start`, `pvsio` and `pvs-ground-evaluator` return an evaluator id.
  For an id of `sample-0`, send `["sample-0","1+2","pvs"]` to `pvsio-eval`.
  Use `["sample-0","quit","pvs"]` to close it. The final result is `"bye!"`.

## Theory proof status

After typechecking a file, read its theory and formula statuses in one request.

```json
{"jsonrpc":"2.0","id":12,"method":"proof-overview","params":["test.pvs"]}
```

For the example above, an initially unproved `alpha` gives this result.

```json
[{"id":"sample","place":[1,0,5,10],"formulas":[
  {"id":"alpha","place":[4,2,4,49],"kind":"formula","status":"untried"}
]}]
```

Each theory includes its full source span, even if it has no formulas.
For each theory, count all rows except `read-only` as proof obligations.
Both `proved-complete` and `proved-incomplete` count as proved in PVS.
The latter still has an incomplete proof chain. Keep `untried`,
`unfinished` and `unchecked` distinct when listing outstanding work.
Generated `tcc` rows can have a null source span. Use `show-tccs` for
their definitions and origins.

This snapshot describes the checked theories in the current PVS process.
Request it again after a proof ends or after changing a proof alternative.
Use `prover-status` for the lifecycle of an individual session and
`show-current-proof` to recover that attempt's script. The snapshot never
starts a typecheck, advances a proof or writes a proof file.

## Expression types

Use `expression-type` with a nonempty, half-open range. The first line of
each document or rendered formula is line 1 and the first column is 0.
In the typechecked `test.pvs` above, the following requests select the
function and then the complete application.

```json
{"jsonrpc":"2.0","id":9,"method":"expression-type","params":["source","test.pvs",[4,32,4,38]]}
{"jsonrpc":"2.0","id":10,"method":"expression-type","params":["source","test.pvs",[4,32,4,41]]}
```

```json
{"jsonrpc":"2.0","id":9,"result":{"expression":"double","type":"[nat -> nat]","place":[4,32,4,38]}}
{"jsonrpc":"2.0","id":10,"result":{"expression":"double(x)","type":"nat","place":[4,32,4,41]}}
```

A resolved name can also include a `definition` object in the same
format as `show-declaration`. Its `filename` and `place` locate the
declaration in its source file, including when the reference appears
in a printed TCC or proof formula. To find the declaration at point,
pass a range covering one character of the identifier. Compound terms
and names without a source declaration omit `definition`.

The result describes the smallest typed term covering the range. Its
`place` can be larger than the selection. PVS supplies the static type of
the checked object, which can be more general than a subtype established
by a judgement. The result is `null` if no typed term covers the selection.

| Kind | Reference | Coordinate system | Extra arguments |
| --- | --- | --- | --- |
| `source` | Path passed to `typecheck` | Saved file | None |
| `tcc` | `file.pvs#theory#obligation` | Exact `definition` string from `show-tccs` | None |
| `sequent` | Proof session id | Exact `formula` string from `antecedents` or `succedents` | Node id, signed formula number, entire formula string |
| `hidden` | Proof session id | Exact `formula` string from `hidden-antecedents` or `hidden-succedents` | Same three proof arguments |

Use the node's `unique-ps-id` and the first element of `labels`. Antecedent
numbers start at -1 and succedent numbers at 1. Hidden formulas are numbered
separately. Keep indentation and line breaks from the server, excluding any
extra display labels. For example, to select `x!1` in `x!1 = x!1` send

```json
{"jsonrpc":"2.0","id":11,"method":"expression-type","params":["sequent","alpha-0",[1,0,1,3],"alpha-1",1,"x!1 = x!1"]}
```

Use the actual ids and text from the proof. PVS checks that the node and
printed formula are still present. A stale formula, a missing node or a
busy proof yields an error. The request inspects the existing typed
objects and leaves the proof at its current step.

## Data, files and side effects

- Paths refer to the server filesystem. A theory reference can be
  `file.pvs#Theory`. A formula can be `file.pvs#Theory#lemma`. Use an
  absolute path when a workspace change could affect resolution.
  Typecheck a source before asking for its semantic data or exports.
- A point is `[line,column]`. A range is
  `[startLine,startColumn,endLine,endColumn]` with a one-based line,
  zero-based column and exclusive end. Sequent occurrences are relative to
  the printed formula. Their declaration ranges refer to source files.
- `add-declaration` and `modify-declaration` take a source path, line and
  proposed declaration text. They typecheck the proposal and return an edit
  for the same saved source version. For example, adding
  `triple(x: nat): nat = 3 * x` before line 4 above returns a zero-width
  range at `[4,2]` with the insertion text. Apply the edit in the client
  and typecheck the saved source. `typecheck` with nonempty content and
  `latex-pvs-file` with supplied content can overwrite server files.
- `Report` collects named documents, messages, warnings, standard output
  and an optional scalar value. Some traditional PVS operations only report
  what happened in these channels. Check warnings even on success.
  The prelude LaTeX exporter uses escaped `alltt` source and reports a
  warning if the native formatter cannot render a theory.
- `dump-pvs-files` exports local source and proof dependencies in the PVS
  `$$$` text format. It excludes server home files and startup scripts.
  `undump-pvs-files` returns named entries for review. The client chooses
  where to store them. `tar-pvs-workspace` writes a sibling archive and
  requires `tar`. `import-pvs-file` refuses existing targets.
- `delete-pvs-file` normally removes a workspace entry. A true second
  argument also deletes the source. `pvs-remove-bin-files`,
  `tar-pvs-workspace` and `download-pvs-patches` require literal `true`.
  Downloading patches uses the configured PVS site and `wget`.
- Settings, library loading and workspace changes affect the server process.
  Serialize them with batch operations. Several operations that rewrite
  proofs, invalidate contexts or change global prover state reject active
  sessions. Use `prover-status` and finish those sessions first.
- Empty native lists can encode as `null`. Flags on declarations often
  use `true` or `null`. Some legacy fields, including `changed` in a
  sequent, use strings. Follow the specific schema for each field.

## Scope and compatibility

The inventory compares top-level `defpvs` declarations in `emacs/*.el`
with the patched server's `list-methods` registry by exact name.
There are 237 distinct commands, 193 name matches, and **44 names
without a matching request**. The comparison counts a GUI variant separately
even when it delegates to another command. The registry also contains methods
that have no `defpvs` command.

The boundary is the state an operation needs. Resolving a declaration with
a file and position, returning a proof script, and interrupting a proof by
session ID all make sense to any client. Editing the caller's unsaved buffer,
setting its window layout, and managing the process that hosts the listener
require access to the client or host. For mixed commands the API exposes
the PVS operation and leaves those decisions to the caller.

| Commands without a same-name request | What to use in a client |
| --- | --- |
| `edit-proof`, `insert-prooflite-script`, `install-proof!` | Use `proof-script`, `display-prooflite-script` and `install-proof`. The client owns editing and insertion. The exclamation mark skips a local check for unbalanced strings. |
| `revert-proof` | The original command only displays a retirement notice. It recommends `display-proofs-formula`, which lists alternatives. |
| `x-prove`, `x-step-proof`, `install-and-x-step-proof`, `x-show-current-proof`, `x-show-proof` | Use `prove`, `step-proof`, `install-and-step-proof`, `show-current-proof` or `proof-script` and render the result in the client. These variants request a Tcl/Tk display. |
| `x-theory-hierarchy`, `x-prover-commands` | Use `theory-hierarchy` and `collect-strategy-names` for the data behind the graphical browsers. |
| `import-theory`, `new-pvs-file`, `new-theory`, `edit-pvs-dump-file`, `save-pvs-buffer`, `save-pvs-file`, `save-some-pvs-files` | Edit and save the client's documents. For example `import-theory` copies theory text into the active buffer and `edit-pvs-dump-file` opens outline mode. |
| `backward-theory`, `forward-theory`, `find-unbalanced-pvs` | Move the cursor or scan a local region, including unsaved text. |
| `status-display`, `pvs-log`, `pvs-speedbar`, `pvs-proofstate-0-frame`, `pvs-proofstate-no-frame`, `set-proofstate-display-style`, `help-pvs` | Display local buffers, navigation panes, shortcut help and proof windows. Use status reports, events and proof states for server data. |
| `latex-proof-view`, `latex-theory-view` | Generate the output with `latex-proof` or `latex-theory`. Choose and run the viewer locally. |
| `print-importchain`, `print-pvs-file`, `print-theory`, `pvs-print-buffer`, `pvs-print-region` | Choose the text, printer and print command in the client. |
| `pvs`, `exit-pvs`, `suspend-pvs`, `load-pvs-emacs-patch-files`, `pvs-status`, `reset-pvs`, `pvs-interrupt-subjob` | Manage the host process, extensions, ILISP command queue and process signals locally. For one running proof use `interrupt-proof` with its session ID. |
| `start-pvs-server`, `stop-pvs-server` | Manage the listener through the host. Starting a stopped listener requires a path independent of the listener itself. |

`pvs-meta-info` reports the running image's `pvs-version` and `build-date`.
When available, `image-release` gives the full release for the image's
embedded build revision. Use this for the runtime version and fall back
to `pvs-version`. The optional `source-release` describes the current
checkout, which can change while the server is running.

For a two-part version such
as `8.1`, the server looks for the highest reachable stable `pvs8.1.N`
tag. If the checkout lacks those tags, it checks for an exact `PVS 8.1.N`
line in a merge message in the same history. If neither is available,
clients can display `pvs-version`. A generated Git description ending in
`.0` does not establish a release.

The patch corrects path serialization in `pvs-meta-info` and the missing
default proof case in `proof-status`. It also normalizes numeric status
markers in the intermediate proof-state encoder. Redefinition warnings for
these three definitions are expected. The registered stock `reset` and
`interrupt` handlers enter the debugger on this SBCL build. The native
`add-prover-hook` expects a callable Lisp hook. These three entries are
marked deprecated in the contract and should be avoided by JSON clients.

## Verification

From the checkout root, in a Python environment with `jsonschema` 4.18+
and, for the live test, `websockets` 15+, run

```sh
python3 emacs/pim/json/schema/check.py
python3 emacs/pim/json/schema/check.py --pvs ./pvs
```

The offline check validates the schema against the Draft 2020-12
metaschema, checks every request example and patch signature, and rejects
malformed calls and mismatched reply types. The live check starts its own
PVS process in a fresh temporary workspace, compares every method and
signature with the running image, and verifies source lookup, expression
types in source, TCCs and visible and hidden formulas, proof persistence
and two independent proof sessions. A registry difference can
indicate that the image has other extensions loaded.

