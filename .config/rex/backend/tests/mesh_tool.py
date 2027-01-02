"""Tiny mesh tools for tests: Python scripts that answer --schema and --call METHOD as docs/mesh-interfaces.md says.

A handler `def m_METHOD():` (dashes of the method name are underscores) reads the call with request() and speaks the JSON
contract: it prints one JSON value on standard output (print(json.dumps(value))) and exits 0, or fails with another exit
code, optionally with a JSON object on standard output and a line on standard error. Schema methods take only the
fields description, params, timeout and max_running."""
import json
import os
import sys

TEMPLATE = '''import json, os, sys, time
SCHEMA = json.loads(%(schema)r)
def request():
    return json.load(sys.stdin)
%(code)s
if sys.argv[-1] == "--schema":
    print(json.dumps(SCHEMA))
elif sys.argv[-2] == "--call":
    globals()["m_" + sys.argv[-1].replace("-", "_")]()
'''


def schema_of(methods, name="demo", **fields):
    return {"protocol": 1, "interface": name, "description": "A demo", "methods": methods, **fields}


def write_script(folder, name, body):
    path = os.path.join(str(folder), name)
    with open(path, "w") as handle:
        handle.write(body)
    return path


def write_tool(folder, methods, code="", name="demo", file="demo.py", **fields):
    """A tool file of the interface NAME with these schema methods. code defines def m_METHOD() for each of them.
    Returns the command as a config.yaml entry holds it."""
    body = TEMPLATE % {"schema": json.dumps(schema_of(methods, name, **fields)), "code": code}
    return [sys.executable, write_script(folder, file, body)]
