#!/usr/bin/env bash
# Version range tests for mead with local Git origins. Requires git and odin.
# Usage: tests/versions.sh [path-to-mead]
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
mead_path=${1:-}
. "$here/lib.sh"

# version_of_lib <tag> <text>: publishes the library with VERSION set to the text.
lib_version() {
	manifest lib
	printf 'package lib\n\nVERSION :: "%s"\n' "$1" > "$work/lib/src/lib.odin"
	publish lib "$1"
}
for v in v1.2.0 v1.9.0 v1.10.0 v2.0.0-beta.1 v2.0.0 not-a-version; do lib_version "$v"; done
use_lib='package main\n\nimport "core:fmt"\nimport "lib"\n\nmain :: proc() {\n\tfmt.println(lib.VERSION)\n}\n'
app() { # app <name> <selector>
	project "$1" "" "$(dep lib lib "$2")"
	printf "$use_lib" > "$work/$1/src/main.odin"
}

app newest 'version=">=1.2.0,<2.0.0"'
expect "a range selects the newest version numerically" 0 "resolved lib: version >=1.2.0,<2.0.0 -> $(commit_of lib v1.10.0 | cut -c1-12) (refs/tags/v1.10.0)" loud newest install
expect "the selected version is built" 0 "v1.10.0" in_project newest run app
expect "tree shows the selected version" 0 'version ">=1.2.0,<2.0.0" -> v1.10.0' in_project newest tree
app exact 'version="1.9.0"'
expect "a bare version is exact" 0 "v1.9.0" bash -c "cd '$work/exact' && '$mead' -q install && '$mead' -q run app"
app stable 'version=">=1.2.0,<2.0.0-rc.1"'
expect "a range prefers stable versions" 0 "v1.10.0" bash -c "cd '$work/stable' && '$mead' -q install && '$mead' -q run app"
app pre 'version=">=1.2.0,<2.0.0" prereleases=#true'
expect "prereleases need permission" 0 "v2.0.0-beta.1" bash -c "cd '$work/pre' && '$mead' -q install && '$mead' -q run app"
app named 'version="=2.0.0-beta.1"'
expect "an exact range can name a prerelease" 0 "v2.0.0-beta.1" bash -c "cd '$work/named' && '$mead' -q install && '$mead' -q run app"
app onlypre 'version=">1.10.0,<2.0.0"'
expect "a range that only prereleases match says so" fail "allow them with" in_project onlypre install
app none 'version=">=3.0.0"'
expect "a range without a match fails" fail 'matches ">=3.0.0"' in_project none install
app broken 'version="^1.2"'
expect "an invalid range is located" fail 'meade.kdl:4:5: invalid version range: "^1.2"' in_project broken install
app mixed 'tag="v1.2.0" prereleases=#true'
expect "prereleases needs a range" fail "apply only to a" in_project mixed install
app nohub 'version=">=1.0.0" version-source="releases"'
expect "release versions need GitHub" fail "needs a GitHub origin" in_project nohub install

lib_version v1.11.0
cp "$work/newest/mead.lock" "$work/lock.bak"
expect "a new version does not change a locked range" 0 "" in_project newest install --locked --offline
expect "the range's lockfile is stable" 0 "" cmp "$work/newest/mead.lock" "$work/lock.bak"
expect "update moves a range forward" 0 "(refs/tags/v1.11.0)" loud newest update lib
expect "add records a range" 0 "(refs/tags/v2.0.0)" bash -c "mkdir -p '$work/added' && cd '$work/added' && '$mead' -q init && '$mead' add 'file://$work/lib' --as lib --version '>=1.0.0' && grep -q 'version=\">=1.0.0\"' meade.kdl"
git_in lib tag 1.2.0 v1.9.0
app twins 'version="1.2.0"'
expect "two commits for one version are ambiguous" fail "name the same version but different commits" in_project twins install

# Ranges across a graph
wrapper() { # wrapper <repo> <selector for lib> <tag>
	manifest "$1" "$(dep lib lib "$2")"
	printf 'package %s\n\nimport "lib"\n\nVERSION :: lib.VERSION\n' "$1" > "$work/$1/src/$1.odin"
	publish "$1" "$3"
}
wrapper wide 'version=">=1.2.0"' v1.0.0
wrapper narrow 'version=">=1.9.0,<1.11.0"' v1.0.0
pair() { # pair <project> <extra KDL> <wide selector> <narrow selector>
	project "$1" "$2" "$(dep wide wide "$3")" "$(dep narrow narrow "$4")"
	printf 'package main\n\nimport "core:fmt"\nimport "wide"\nimport "narrow"\n\nmain :: proc() {\n\tfmt.println(wide.VERSION, narrow.VERSION)\n}\n' > "$work/$1/src/main.odin"
}
pair overlap "" 'tag="v1.0.0"' 'tag="v1.0.0"'
expect "overlapping ranges share the newest common version" 0 "v1.10.0 v1.10.0" bash -c "cd '$work/overlap' && '$mead' -q install && '$mead' -q run app"
expect "a shared range reinstalls from the lock" 0 "" in_project overlap install --locked --offline
wrapper pinned 'tag="v1.9.0"' v1.0.0
project withtag "" "$(dep wide wide 'tag="v1.0.0"')" "$(dep pinned pinned 'tag="v1.0.0"')"
expect "an exact tag inside a range wins" 0 "$(commit_of lib v1.9.0)" bash -c "cd '$work/withtag' && '$mead' -q install && cat mead.lock"
wrapper future 'version=">=2.0.0"' v1.0.0
project disjoint "" "$(dep narrow narrow 'tag="v1.0.0"')" "$(dep future future 'tag="v1.0.0"')"
expect "disjoint ranges conflict" fail 'the project -> future -> lib  version ">=2.0.0" (newest match v2.0.0)' in_project disjoint install
outside="overrides {
    override \"file://$work/lib\" tag=\"v1.2.0\"
}"
project disjoint "$outside" "$(dep future future 'tag="v1.0.0"')"
expect "an override outside a declared range is an error" fail 'the project -> future -> lib needs version ">=2.0.0"' in_project disjoint install
git_in lib checkout -q -b patched
git_in lib commit -q --allow-empty -m patched
project disjoint "overrides {
    override \"file://$work/lib\" branch=\"patched\"
}" "$(dep future future 'tag="v1.0.0"')"
expect "an override without a version is the consumer's choice" 0 "" in_project disjoint install
git_in lib checkout -q main

# Selecting an older lib-dependent version changes which manifest applies.
wrapper wide 'version=">=2.0.0"' v2.0.0
project shifting "" "$(dep wide wide 'version=">=1.0.0"')" "$(dep limiter limiter 'tag="v1"')"
manifest limiter "$(dep wide wide 'version="<2.0.0"')"
printf 'package limiter\n' > "$work/limiter/src/limiter.odin"
publish limiter v1
expect "constraints from a replaced version are dropped" 0 "" in_project shifting install
expect "the graph settles on the constrained version" 0 "$(commit_of wide v1.0.0)" cat "$work/shifting/mead.lock"

finish
