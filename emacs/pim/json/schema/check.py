"""Check the standalone contract, optionally against a local PVS image."""

import argparse
import json
import queue
import re
import subprocess
import tempfile
import threading
import time
from contextlib import contextmanager
from pathlib import Path

from jsonschema import Draft202012Validator

HERE = Path(__file__).resolve().parent
PATCH = HERE.parent / "pvs-json-methods-patch.lisp"
SCHEMA = json.loads((HERE / "pvs-jsonrpc.schema.json").read_text())
DEFS = SCHEMA["$defs"]
METHODS = {name for name, entry in DEFS.items() if "x-source" in entry}
VALIDATOR = Draft202012Validator(SCHEMA)


def validator(name):
    return VALIDATOR.evolve(schema={"$ref": f"#/$defs/{name}"})


def check_contract():
    Draft202012Validator.check_schema(SCHEMA)
    assert DEFS["Call"]["oneOf"] == [
        {"$ref": f"#/$defs/{name}"} for name in sorted(METHODS)
    ]
    # Compare the positional interfaces in the patch to the named tuples.
    declarations = re.findall(r"^\(defrequest (\S+) \(([^)]*)\)", PATCH.read_text(), re.M)
    assert len(declarations) == len(dict(declarations))
    assert set(dict(declarations)) == {
        key for key in METHODS if DEFS[key]["x-source"] != "native"
    }
    for key, args in declarations:
        params = DEFS[key]["properties"]["params"]
        required, _, optional = args.partition("&optional")
        assert required.split() + optional.split() == [
            item["title"] for item in params.get("prefixItems", [])
        ], key
        assert len(required.split()) == params["minItems"], key

    for key in METHODS:
        method = DEFS[key]
        example = method["examples"][0]
        params = method["properties"]["params"]
        assert method["properties"]["method"] == {"const": key}
        assert method["$defs"]["result"]["$ref"].split("/")[-1] in DEFS
        assert method["description"]
        assert all(p["description"] for p in params.get("prefixItems", []))
        check = validator(key)
        for case in method["examples"]:
            check.validate(case)
        check.validate({k: v for k, v in example.items() if k != "id"})
        assert not check.is_valid(dict(example, params=[None] * (params["maxItems"] + 1)))
        without_params = {k: v for k, v in example.items() if k != "params"}
        assert check.is_valid(without_params) == (params["minItems"] == 0)

    sample = DEFS["typecheck"]["examples"][0]
    for bad in (dict(method="unknown"), dict(id=None), dict(jsonrpc="1.0"),
                dict(params={}), dict(params=[]), dict(params=["test.pvs", None, "false"])):
        assert not VALIDATOR.is_valid(dict(sample, **bad)), bad
    for key, params in [
        ("term-at", ["test.pvs", [0, 3]]),
        ("term-at", ["test.pvs", [3, 2, 1]]),
        ("expression-type", ["source", "test.pvs", [1, 0]]),
        ("expression-type", ["source", "test.pvs", [1, 0, 1, 3], "node"]),
        ("expression-type", ["sequent", "a", [1, 0, 1, 3]]),
        ("expression-type", ["hidden", "a", [1, 0, 1, 3], "alpha-1", 0, "p!1"]),
        ("proof-command", [42, "(quit)"]),
        ("pvs-remove-bin-files", [False]),
        ("pvsio-eval", ["s-0", "2+3", "other"]),
    ]:
        assert not validator(key).is_valid(dict(sample, method=key, params=params))
    VALIDATOR.validate({"jsonrpc": "2.0", "method": "pvsMessage", "id": 1, "message": "Checking"})
    VALIDATOR.validate({"jsonrpc": "2.0", "method": "list-methods"})
    assert not validator("proof-context/$defs/reply").is_valid("node")
    reply = {"jsonrpc": "2.0", "result": [], "id": 1}
    VALIDATOR.validate(reply)
    validator("Exchange").validate({"request": sample, "response": reply})
    assert not validator("Exchange").is_valid(
        {"request": sample, "response": dict(reply, result="not a theory list")}
    )
    assert not VALIDATOR.is_valid(dict(reply, error={"code": 1, "message": "invalid"}))
    print(f"Validated {len(METHODS)} method contracts and {len(declarations)} patch signatures.")


@contextmanager
def local_server(pvs, directory):
    """Launch the requested image with a disposable workspace, never an existing session."""
    from websockets.sync.client import connect

    output = queue.Queue()
    command = [str(pvs), "-raw", "-q", "-L", str(PATCH), "-port", "37671"]
    with subprocess.Popen(command, cwd=directory, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT, text=True) as proc:
        def read_log():
            for line in proc.stdout:
                output.put(line)
            output.put(None)

        threading.Thread(target=read_log, daemon=True).start()
        try:
            while True:
                line = output.get(timeout=30)
                if line is None or "Error executing" in line:
                    raise RuntimeError(f"PVS failed to start: {line}")
                match = re.search(r"Listening on 127\.0\.0\.1:(\d+)", line)
                if match:
                    break
            # Clack may announce the port before its acceptor is ready.
            # Retry only the initial connection, never a proof step.
            deadline = time.monotonic() + 3
            while True:
                try:
                    socket = connect(f"ws://127.0.0.1:{match[1]}/", proxy=None, max_size=None)
                    break
                except ConnectionRefusedError:
                    if proc.poll() is not None or time.monotonic() >= deadline:
                        raise
                    time.sleep(0.1)
            with socket:
                yield socket
        finally:
            if proc.poll() is None:
                proc.stdin.write("(pvs-ws:stop-pvs-server)\n")
                proc.stdin.close()
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    proc.terminate()


def check_latex(call, directory):
    """Documented exports keep TeX outside alltt and the source tree intact."""
    base = directory / "foundation.pvs"
    base.write_text(r"""foundation: THEORY
BEGIN
  % @tex theory
  % | \section{Imported theory}
  % @endtex
  % @tex declaration
  % | \textbf{Units} $x$.
  % @endtex
  units: nat = 1
END foundation
""")
    source = directory / "manual.pvs"
    source.write_text(r"""manual: THEORY
BEGIN % unrelated
  % @tex theory
  % | An introduction.
  % |
  % | Second paragraph.
  % @endtex
  % @tex declaration
  % | The import.
  % @endtex
  IMPORTING foundation
  % @tex declaration
  % | The pair.
  % @endtex
  x, y: VAR nat
  % @tex declaration
  % | \documentclass[12pt]{article}
  % | \newcommand{\docnumber}{42}
  % | \begin{document}
  % | First overload \docnumber. % trailing comment
  % | \end{document}
  % @endtex
  bump(n: int): int = n + 1
  % @tex declaration
  % | Second overload.
  % | \[ f(x) = x + 2. \]
  % @endtex
  bump(n: real): real = n + 2
  % ordinary PVS comment
  % @tex declaration
  % | unfinished block
  last: bool = TRUE
END manual

vacant: THEORY
BEGIN
  % @tex theory
  % | No declarations.
  % @endtex
END vacant

bounds[n: nat]: THEORY
BEGIN
  % @tex theory
  % | Bounds on $n$.
  % @endtex
  ASSUMING
    % @tex declaration
    % | Lower bound.
    % @endtex
    minimum: ASSUMPTION 1 < n
  ENDASSUMING
END bounds
""")
    saved = source.read_bytes()
    call("typecheck", str(base))
    call("typecheck", str(source))
    outline = call("source-outline", str(source))
    ref = f"{source}#manual"
    for method in ("latex-theory", "latex-importchain", "latex-pvs-file"):
        main = Path(call(method, str(source) if method == "latex-pvs-file" else ref)["main-file"])
        root = main.read_text()
        assert root.count(r"\documentclass") == 1
        assert root.index(r"\newcommand{\docnumber}") < root.index(r"\begin{document}")
        spec = (main.parent / "manual.tex").read_text()
        assert "ordinary PVS comment" not in spec and "unfinished block" not in spec
        assert "@tex" not in spec and "@endtex" not in spec and r"\documentclass" not in spec
        code = re.findall(r"\\begin\{alltt\}(.*?)\\end\{alltt\}", spec, re.S)
        assert len(code) == 5
        assert r"\pvskey{BEGIN}" in code[0] and r"\pvskey{IMPORTING}" in code[1]
        assert r"\pvskey{VAR}" in code[2] and r"\pvsid{bump}" in code[3] and r"\pvsid{bump}" in code[4]
        for note, index in [("An introduction.\n\nSecond paragraph.", 1), ("The import.", 1),
                            ("The pair.", 2), (r"First overload \docnumber. % trailing comment", 3),
                            (r"\[ f(x) = x + 2. \]", 4)]:
            assert spec.count(note) == 1
            prefix = spec[:spec.index(note)]
            assert prefix.count(r"\begin{alltt}") == prefix.count(r"\end{alltt}") == index
        if method == "latex-importchain":
            assert r"\input{foundation}" in root
            imported = (main.parent / "foundation.tex").read_text()
            assert imported.index(r"\section{Imported theory}") < imported.index(r"\textbf{Units}")
        if method == "latex-pvs-file":
            assert r"\input{vacant}" in root
            empty = (main.parent / "vacant.tex").read_text()
            assert (empty.index(r"\pvskey{BEGIN}") < empty.index("No declarations.")
                    < empty.index(r"\pvskey{END}"))
            bounds = (main.parent / "bounds.tex").read_text()
            assert (bounds.index("Bounds on $n$.") < bounds.index(r"\pvskey{ASSUMING}")
                    < bounds.index("Lower bound.") < bounds.index(r"\pvsid{minimum}"))
    assert call("source-outline", str(source)) == outline and source.read_bytes() == saved



def check_server(socket, source):
    counter = 0

    def call(method, *params, fails=False):
        nonlocal counter
        counter += 1
        request = dict(jsonrpc="2.0", id=counter, method=method, params=list(params))
        validator(method).validate(request)
        socket.send(json.dumps(request))
        while True:
            packet = json.loads(socket.recv(timeout=30))
            if "method" not in packet:
                break
            validator("ServerEvent").validate(packet)
            assert packet["method"] == "pvsMessage" and packet["id"] == counter
        validator(f"{method}/$defs/reply").validate(packet)
        assert packet["id"] == counter, packet
        assert ("error" in packet) == fails, (method, packet)
        return packet.get("result")

    listed = call("list-methods")
    assert sorted(METHODS) == sorted(listed), (METHODS - set(listed), set(listed) - METHODS)
    for name in listed:
        signature = call("help", name)["argspec"][0] or []
        params = DEFS[name]["properties"]["params"]
        minimum = signature.index("&optional") if "&optional" in signature else len(signature)
        assert params["minItems"] == minimum, name
        assert params["maxItems"] == len(signature) - signature.count("&optional"), name

    file = source.name
    formula = f"{source}#sample#alpha"
    meta = call("pvs-meta-info")
    assert meta["pvs-path"]
    for key in ("source-release", "image-release"):
        if key in meta:
            assert meta[key].startswith(meta["pvs-version"] + ".")
    call("source-outline", file, fails=True)
    call("proof-overview", file, fails=True)
    assert call("typecheck-importchain", file)[0]["id"] == "sample"
    outline = call("source-outline", str(source))
    assert [row["id"] for row in outline[0]["decls"]] == ["double", "alpha", "beta", "half", "premise"]
    assert outline[1] == {"id": "empty", "place": [9, 0, 11, 9], "decls": []}
    overview = call("proof-overview", str(source))
    assert overview[0]["place"] == [1, 0, 8, 10]
    assert overview[1] == {"id": "empty", "place": [9, 0, 11, 9], "formulas": []}
    rows = {row["id"]: row for row in overview[0]["formulas"]}
    assert rows["alpha"]["status"] == "untried" and rows["alpha"]["kind"] == "formula"
    assert rows["half_TCC1"]["kind"] == "tcc" and rows["half_TCC1"]["place"] is None
    assert rows["premise"]["status"] == "read-only" and rows["premise"]["kind"] == "axiom"
    assert call("find-theory", "sample")["text"].startswith("sample: THEORY")
    declaration = call("show-declaration", file, [4, 34])
    assert declaration["declname"] == "double"
    name = call("expression-type", "source", file, [4, 32, 4, 38])
    assert name["type"] == "[nat -> nat]"
    assert name["definition"] == declaration
    assert call("expression-type", "source", file, [4, 32, 4, 41]) == {
        "expression": "double(x)", "type": "nat", "place": [4, 32, 4, 41]
    }
    assert call("expression-type", "source", file, [4, 39, 4, 40])["type"] == "nat"
    assert call("expression-type", "source", file, [3, 2, 4, 40]) is None
    call("expression-type", "source", file, [4, 41, 4, 32], fails=True)
    tcc = next(t for t in call("show-tccs", "test.pvs#sample") if t["id"] == "half_TCC1")
    col = tcc["definition"].rindex("x")
    assert call("expression-type", "tcc", f"{source}#sample#half_TCC1",
                [1, col, 1, col + 1])["type"] == "real"
    assert any(d["declname"] == "alpha" for d in call("whereis-declaration-used", file, [3, 3]))
    assert call("pvs-sizeof-proofs-theory", "sample")["total"] == 0
    insert = call("add-declaration", file, 4, "triple(x: nat): nat = 3 * x")
    assert insert["place"] == [4, 2, 4, 2]
    replace = call("modify-declaration", file, 3, "double(x: nat): nat = 2 * x")
    assert replace["place"] == [3, 2, 3, 29]
    call("modify-declaration", file, 3, "double(x: nat): nat = TRUE", fails=True)
    assert "triple" not in source.read_text() and "x + x" in source.read_text()
    assert call("proof-status", formula) is None
    assert call("undump-pvs-files", call("dump-pvs-files", file))[0]["text"] == source.read_text()
    call("typecheck", "missing-file", fails=True)
    call("install-proof", formula, '("" (postpone))')
    call("install-proof", formula, call("proof-script", formula))
    assert call("display-proofs-formula", formula)
    call("pvs-set-all-prompt-behavior", "noquestions")
    a = call("step-proof", formula)["states"][-1]["id"]
    b = call("prove", f"{source}#sample#beta")[-1]["id"]
    assert a != b
    initial = call("refresh-proofstate", a)[-1]
    assert initial["id"] == a
    text = initial["sequent"]["succedents"][0]["formula"]
    col = text.index("double")
    ref = call("expression-type", "sequent", a, [1, col, 1, col + 1],
               initial["unique-ps-id"], 1, text)
    assert ref["definition"] == name["definition"]
    assert call("refresh-proofstate", b)[-1]["id"] == b
    assert call("ancestry", a)["documents"]
    snapshot = call("proof-context", b)
    assert not snapshot["ancestors"] and not snapshot["siblings"] and "sequent" not in snapshot
    step = call("proof-command", b, "(skolem!)")[-1]
    rendered = step["sequent"]["succedents"][0]["formula"]
    col = rendered.index("a!1")
    args = ["sequent", b, [1, col, 1, col + 3], step["unique-ps-id"], 1]
    assert call("expression-type", *args, rendered)["type"] == "bool"
    call("expression-type", *args, "stale formula", fails=True)
    call("expression-type", "sequent", a, *args[2:], rendered, fails=True)
    snapshot = call("proof-context", b)
    assert snapshot["ancestors"][0]["rule"].lower() == "(skolem!)"
    root = snapshot["ancestors"][0]["unique-ps-id"]
    assert call("proof-context", b, root)["sequent"]["succedents"]
    call("proof-context", b, "missing-node", fails=True)
    call("proof-command", a, "(quit)")
    assert call("prover-status", b)[0]["status"] == "active"
    call("refresh-proofstate", a, fails=True)
    partial = call("show-current-proof", b)["documents"][0]["text"]
    assert "(SKOLEM!)" in partial and "(POSTPONE)" in partial
    call("proof-command", b, "(quit)")
    assert call("show-current-proof", b)["documents"][0]["text"] == partial
    assert call("prover-status", b)[0]["status"] == "quit"
    def beta_status():
        rows = call("proof-overview", file)[0]["formulas"]
        return next(row["status"] for row in rows if row["id"] == "beta")

    assert beta_status() == "unfinished"
    c = call("prove-formula", f"{source}#sample#beta")[-1]["id"]
    call("proof-command", c, "(grind)")
    assert call("prover-status", c)[0]["status"] == "proved"
    assert beta_status() == "proved-complete"
    complete = call("show-current-proof", c)["documents"][0]["text"]
    assert "(GRIND)" in complete and "(POSTPONE)" not in complete
    assert call("show-current-proof", b)["documents"][0]["text"] == partial
    # Hidden and visible lists are numbered independently. Query the exact
    # rendered antecedent on both sides of a hide command.
    d = call("prove", f"{source}#sample#beta")[-1]["id"]
    call("proof-command", d, "(skolem!)")
    visible = call("proof-command", d, '(case "b!1")')[-1]
    for kind, side in (("sequent", "antecedents"), ("hidden", "hidden-antecedents")):
        state = visible if kind == "sequent" else call("proof-command", d, "(hide -1)")[-1]
        entry = state["sequent"][side][0]
        text = entry["formula"]
        col = text.index("b!1")
        assert entry["labels"][0] == -1
        assert call("expression-type", kind, d, [1, col, 1, col + 3],
                    state["unique-ps-id"], -1, text)["type"] == "bool"
    call("proof-command", d, "(quit)")
    call("show-current-proof", "not-a-session", fails=True)
    call("refresh-proofstate", c, fails=True)
    extra = source.with_name("outline.pvs")
    extra.write_text(
        "outline: THEORY\nBEGIN\n"
        "  x, y: VAR nat\n"
        "  choice: DATATYPE\n  BEGIN\n    one: one?\n    two: two?\n  END choice\n"
        "END outline\n"
    )
    call("typecheck", str(extra))
    assert call("source-outline", str(extra))[0]["decls"] == [
        {"id": "x, y", "place": [3, 2, 3, 15]},
        {"id": "choice", "place": [4, 2, 8, 12]},
    ]
    check_latex(call, source.parent)
    print(f"Checked the registry, all help signatures and {counter} WebSocket exchanges.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pvs", type=Path, help="Run a live integration test with this PVS executable")
    options = parser.parse_args()
    check_contract()
    if options.pvs:
        with tempfile.TemporaryDirectory(prefix="pvs-contract-") as directory:
            source = Path(directory).resolve() / "test.pvs"
            source.write_text(
                "sample: THEORY\nBEGIN\n"
                "  double(x: nat): nat = x + x\n"
                "  alpha: LEMMA FORALL (x: nat): double(x) = x + x\n"
                "  beta: LEMMA FORALL (a, b: bool): a AND b IMPLIES a\n"
                "  half(x: real): real = 1 / x\n"
                "  premise: AXIOM TRUE\n"
                "END sample\n"
                "empty: THEORY\nBEGIN\nEND empty\n"
            )
            with local_server(options.pvs.resolve(), source.parent) as socket:
                check_server(socket, source)


if __name__ == "__main__":
    main()
