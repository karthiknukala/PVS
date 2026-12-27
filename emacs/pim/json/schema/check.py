"""Check the standalone contract, optionally against a local PVS image."""

import argparse
import json
import queue
import re
import subprocess
import tempfile
import threading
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
        check.validate(example)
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
        ("proof-command", [42, "(quit)"]),
        ("pvs-remove-bin-files", [False]),
        ("pvsio-eval", ["s-0", "2+3", "other"]),
    ]:
        assert not validator(key).is_valid(dict(sample, method=key, params=params))
    VALIDATOR.validate({"jsonrpc": "2.0", "method": "pvsMessage", "id": 1, "message": "Checking"})
    VALIDATOR.validate({"jsonrpc": "2.0", "method": "list-methods"})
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
            with connect(f"ws://127.0.0.1:{match[1]}/", proxy=None, max_size=None) as socket:
                yield socket
        finally:
            if proc.poll() is None:
                proc.stdin.write("(pvs-ws:stop-pvs-server)\n")
                proc.stdin.close()
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    proc.terminate()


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
    assert call("pvs-meta-info")["pvs-path"]
    assert call("typecheck-importchain", file)[0]["id"] == "sample"
    assert call("find-theory", "sample")["text"].startswith("sample: THEORY")
    assert call("show-declaration", file, [4, 34])["declname"] == "double"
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
    assert call("refresh-proofstate", a)[-1]["id"] == a
    assert call("refresh-proofstate", b)[-1]["id"] == b
    assert call("ancestry", a)["documents"]
    call("proof-command", a, "(quit)")
    assert call("prover-status", b)[0]["status"] == "active"
    call("refresh-proofstate", a, fails=True)
    call("proof-command", b, "(quit)")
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
                "END sample\n"
            )
            with local_server(options.pvs.resolve(), source.parent) as socket:
                check_server(socket, source)


if __name__ == "__main__":
    main()
