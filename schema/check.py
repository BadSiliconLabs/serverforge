#!/usr/bin/env python3
"""check.py SCHEMA < document : validate a serverforge JSON report against its schema.
Enough JSON Schema for these schemas (type incl. lists, required, properties, items, enum), standard
library only, so CI needs nothing extra. Exit 0 when valid, 1 with the problems listed otherwise."""
import json, sys

TYPES = {"object": dict, "array": list, "string": str, "integer": int, "boolean": bool, "null": type(None), "number": (int, float)}


def check(doc, schema, path="$"):
    errs = []
    t = schema.get("type")
    if t:
        ts = t if isinstance(t, list) else [t]
        ok = any(isinstance(doc, TYPES[x]) and not (x in ("integer", "number") and isinstance(doc, bool)) for x in ts)
        if not ok:
            return [f"{path}: expected {t}, got {type(doc).__name__}"]
    if "enum" in schema and doc not in schema["enum"]:
        errs.append(f"{path}: {doc!r} not one of {schema['enum']}")
    if isinstance(doc, dict):
        errs += [f"{path}: missing '{k}'" for k in schema.get("required", []) if k not in doc]
        for k, sub in schema.get("properties", {}).items():
            if k in doc:
                errs += check(doc[k], sub, f"{path}.{k}")
    if isinstance(doc, list) and "items" in schema:
        for i, item in enumerate(doc):
            errs += check(item, schema["items"], f"{path}[{i}]")
    return errs


if __name__ == "__main__":
    errors = check(json.load(sys.stdin), json.load(open(sys.argv[1])))
    for e in errors:
        print(e, file=sys.stderr)
    sys.exit(1 if errors else 0)
