#!/usr/bin/env bash
# Editor integration tests for `mead lsp`. Requires git, odin, and python3.
# Set MEAD_TEST_OLS, or put ols on PATH, to include the real language server.
# Usage: tests/editor.sh [path-to-mead]
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
mead_path=${1:-}
. "$here/lib.sh"

manifest lib
printf 'package lib\n\nVALUE :: 42\n' > "$work/lib/src/lib.odin"
publish lib v1
project app "" "$(dep lib lib 'tag="v1"')"
printf 'package main\n\nimport "core:fmt"\nimport "lib"\n\nmain :: proc() {\n\tfmt.println(lib.VALUE)\n}\n' > "$work/app/src/main.odin"
(cd "$work/app" && "$mead" -q install) || exit 1
python3 "$here/editor.py" "$mead" "$work/app"
