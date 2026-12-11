#!/bin/sh
set -eu
script_dir=$(CDPATH= cd -P "$(dirname "$0")" && pwd)
exec python3 - "$script_dir" "$@" <<'PY'
import argparse
import ast
import json
from pathlib import Path
import sys
from tempfile import NamedTemporaryFile

folder = Path(sys.argv[1])
parser = argparse.ArgumentParser(
    prog="build-oscal-json-packages.sh",
    description="Run the local package exporter and write its ZIP to the current directory.",
)
mode = parser.add_mutually_exclusive_group(required=True)
mode.add_argument("connection", nargs="?", help="Name of your Snowflake DEV connection in connections.toml")
mode.add_argument("--print-cell", action="store_true", help="Print the existing exporter as plain Python")
parser.add_argument("--exporter", type=Path, default=folder / "build-oscal-json-packages.ipynb",
                    help="Local exporter file (.py or .ipynb)")
args = parser.parse_args(sys.argv[2:])
if not args.exporter.is_file():
    parser.exit(2, f"Missing {args.exporter}. Run from the repository or supply --exporter FILE.\n")
source = args.exporter.read_text(encoding="utf-8-sig")
if args.exporter.suffix == ".ipynb":
    cells = [cell for cell in json.loads(source)["cells"] if cell["cell_type"] == "code"]
    if len(cells) != 1:
        parser.error("Expected the project's single-cell exporter.")
    source = "".join(cells[0]["source"])
if args.print_cell:
    sys.stdout.write(source)
    sys.exit(0)

# Load definitions and replace the notebook's download button with local file output.
tree = ast.parse(source, filename=str(args.exporter))
last = tree.body[-1] if tree.body else None
if not (isinstance(last, ast.Expr) and isinstance(last.value, ast.Call)
        and isinstance(last.value.func, ast.Name) and last.value.func.id == "run_export"
        and not last.value.args and not last.value.keywords):
    parser.error("Expected the local exporter to end with run_export().")
tree.body.pop()
namespace = {"__name__": "local_package_exporter", "__file__": str(args.exporter)}
exec(compile(tree, str(args.exporter), "exec"), namespace)
diagnostics = None

def write_zip(content, *, diagnostics_only=False):
    global diagnostics
    prefix = "oscal-diagnostics-" if diagnostics_only else "oscal-packages-"
    out = NamedTemporaryFile(dir=Path.cwd(), prefix=prefix, suffix=".zip", delete=False)
    path = Path(out.name)
    try:
        with out:
            out.write(content)
    except BaseException:
        path.unlink(missing_ok=True)
        raise
    diagnostics = diagnostics_only
    print(f"Saved ZIP: {path}")

try:
    from snowflake.snowpark import Session
except ModuleNotFoundError as error:
    if error.name not in {"snowflake", "snowflake.snowpark"}:
        raise
    parser.exit(2, "Install snowflake-snowpark-python in your Python 3 environment.\n")
namespace["download_archive"] = write_zip
with Session.builder.config("connection_name", args.connection).create():
    namespace["run_export"]()
sys.exit(0 if diagnostics is False else 1)
PY
