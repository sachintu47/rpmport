#!/usr/bin/env python3
"""Validate z/OS dataset manifest JSON files against the v1 schema."""

import json
import sys
from pathlib import Path

from jsonschema import Draft202012Validator

HERE = Path(__file__).resolve().parent
SCHEMA_PATH = HERE / "zos-dataset-manifest.schema.json"
DEFAULT_MANIFEST = HERE / "zos-dataset-manifest.example.json"


def main(argv):
    schema = json.loads(SCHEMA_PATH.read_text())
    Draft202012Validator.check_schema(schema)
    validator = Draft202012Validator(schema)

    paths = [Path(p) for p in argv[1:]] or [DEFAULT_MANIFEST]
    failed = False
    for path in paths:
        try:
            data = json.loads(path.read_text())
        except Exception as exc:
            print(f"{path}: JSON parse error: {exc}", file=sys.stderr)
            failed = True
            continue
        errors = sorted(validator.iter_errors(data), key=lambda e: list(e.path))
        if errors:
            failed = True
            for err in errors:
                loc = ".".join(str(x) for x in err.path) or "<root>"
                print(f"{path}: {loc}: {err.message}", file=sys.stderr)
        else:
            print(f"{path}: OK")
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
