#!/usr/bin/env bash
# Compiled library tests for mead with local Git origins.
# Requires git, odin, and binutils (ld, objcopy, ar, nm).
# Usage: tests/library.sh [path-to-mead]
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
mead_path=${1:-}
. "$here/lib.sh"

# A library whose implementation uses the Odin runtime, a map, and a dependency.
manifest words
printf 'package words\n\nSUFFIX :: "!"\n' > "$work/words/src/words.odin"
publish words v1

mkdir -p "$work/geo/abi" "$work/geo/bind_static" "$work/geo/bind_shared"
geo_manifest() { # geo_manifest <extra exported symbol or empty>
	local kind
	printf 'schema 1\npackage "geo" path="abi"\ndependencies {\n    dependency %s\n}\ntargets {\n' "$(dep words words 'tag="v1"')"
	for kind in static shared; do
		printf '    target "geo_%s" kind="%s-library" path="abi" {\n        abi bindings="bind_%s" init="geo_init" memory="library" {\n            exports "geo_init" "geo_add" "geo_count" "geo_label" %s\n        }\n    }\n' "$kind" "$kind" "$kind" "$1"
	done
	printf '    target "plain" kind="static-library" path="abi"\n}\n'
}
geo_manifest "" > "$work/geo/meade.kdl"
cat > "$work/geo/abi/geo.odin" <<'ODIN'
package geo

import "base:runtime"
import "core:strings"
import "words"

counts: map[string]int

@(export)
geo_init :: proc "c" () {
	context = runtime.default_context()
	#force_no_inline runtime._startup_runtime()
}

@(export)
geo_add :: proc "c" (a, b: i32) -> i32 {
	return a + b
}

@(export)
geo_count :: proc "c" (word: cstring) -> i32 {
	context = runtime.default_context()
	counts[strings.clone_from_cstring(word)] += 1
	return i32(counts[string(word)])
}

@(export)
geo_label :: proc "c" () -> cstring {
	context = runtime.default_context()
	return strings.clone_to_cstring(strings.concatenate({strings.to_upper("geo"), words.SUFFIX}))
}
ODIN
cat > "$work/geo/bind_static/geo.odin" <<'ODIN'
package geo_bindings

foreign import lib "geo_static"

@(default_calling_convention = "c", link_prefix = "geo_")
foreign lib {
	init :: proc() ---
	add :: proc(a, b: i32) -> i32 ---
	count :: proc(word: cstring) -> i32 ---
	label :: proc() -> cstring ---
}
ODIN
sed 's/foreign import lib "geo_static"/foreign import lib {\n\t"geo_shared",\n}/' "$work/geo/bind_static/geo.odin" > "$work/geo/bind_shared/geo.odin"
publish geo v1

consumer() { # consumer <name> <library target> [tag]
	project "$1" "" "$(dep geo geo "tag=\"${3:-v1}\" library=\"$2\"")"
	# The program uses its own map and runtime beside the library's.
	printf 'package main\n\nimport "core:fmt"\nimport "geo"\n\nmain :: proc() {\n\tgeo.init()\n\tm: map[string]int\n\tm["a"] = 5\n\tgeo.count("x")\n\tfmt.println(geo.add(2, 3), geo.count("x"), geo.label(), m["a"])\n}\n' > "$work/$1/src/main.odin"
}
consumer static geo_static
consumer shared geo_shared
expect "a static library installs" 0 'building library "geo_static" of "geo"' loud static install
expect "a static library links and runs beside the program's runtime" 0 "5 2 GEO! 5" in_project static run app
expect "only declared symbols are global" 0 "geo_add geo_count geo_init geo_label" bash -c "nm -g --defined-only '$work/static/deps/.libs/geo/geo_static/libgeo_static.a' | awk 'NF==3 {print \$3}' | sort | xargs"
expect "a shared library installs" 0 "" in_project shared install
expect "a shared library links and runs" 0 "5 2 GEO! 5" in_project shared run app
expect "a shared library is placed beside the program" 0 "" test -f "$work/shared/.mead/bin/libgeo_shared.so"
expect "a program with a shared library can move" 0 "5 2 GEO! 5" bash -c "cp -r '$work/shared/.mead/bin' '$work/moved' && cd / && '$work/moved/app'"
expect "a shared library hides its other symbols" 0 "geo_add geo_count geo_init geo_label" bash -c "nm -D --defined-only '$work/shared/deps/.libs/geo/geo_shared/libgeo_shared.so' | awk 'NF==3 {print \$3}' | sort | xargs"
expect "installing again builds nothing" 0 "installed 2 dependencies" loud static install --locked --offline
expect "a second project reuses the cached library" 0 "reusing cached build of library" bash -c "cp -r '$work/static' '$work/again' && rm -rf '$work/again/deps' '$work/again/.mead' && cd '$work/again' && '$mead' install --locked --offline"
sed -i 's/return a + b/return a + b + 100/' "$work/again/deps/geo/abi/geo.odin"
sed -i 's/"!"/"?"/' "$work/again/deps/words/src/words.odin"
rm -rf "$work/cache/artifacts" "$work/again/deps/.libs"
expect "a library is rebuilt from its commit, not from edited files" 0 'building library "geo_static"' loud again install --locked --offline
expect "edited files never reach the shared cache" 0 "5 2 GEO! 5" in_project again run app
expect "installed bindings stay unchanged" 0 'foreign import lib "geo_static"' cat "$work/static/deps/geo/bind_static/geo.odin"
expect "env describes the contract" 0 "returned memory is freed by: library" in_project static env
expect "tree names the linked target" 0 "library=geo_static" in_project static tree
rm "$work/static/deps/.libs/geo/geo_static/libgeo_static.a"
expect "build notices a missing library" fail 'library "geo_static" of "geo" is not installed' in_project static build app
expect "install restores a missing library" 0 "" in_project static install
expect "a restored library links" 0 "5 2 GEO! 5" in_project static run app
rm -rf "$work/static/deps"
expect "install restores a missing deps directory" 0 "" in_project static install --locked --offline
expect "a program builds from restored dependencies" 0 "5 2 GEO! 5" in_project static run app
project static "" "$(dep geo geo 'tag="v1"')"
expect "switching to the source package needs an update" fail "mead update geo" in_project static install
expect "the source package replaces the library" 0 "" bash -c "cd '$work/static' && '$mead' -q update geo && test ! -e deps/.libs/geo"

consumer missing plain
expect "a target without an abi cannot be linked" fail 'no library target "plain" with an `abi` (it has: geo_static, geo_shared)' in_project missing install
geo_manifest '"geo_gone"' > "$work/geo/meade.kdl"
publish geo v2
consumer gone geo_static v2
expect "a declared symbol must exist (static)" fail "does not export: geo_gone" in_project gone install
consumer gone geo_shared v2
expect "a declared symbol must exist (shared)" fail "does not export: geo_gone" in_project gone install
expect "a failed library build installs nothing" 0 "" bash -c "test ! -e '$work/gone/mead.lock' && test ! -e '$work/gone/deps'"
expect "authors get the same check from build" fail "does not export: geo_gone" bash -c "cd '$work/geo' && '$mead' -q install && '$mead' -q build geo_static"

# Tools can link compiled libraries too.
mkdir -p "$work/teller/cmd"
printf 'schema 1\npackage "teller"\ndependencies {\n    dependency %s\n}\ntargets {\n    target "teller" kind="executable" path="cmd"\n}\n' "$(dep geo geo 'tag="v1" library="geo_shared"')" > "$work/teller/meade.kdl"
printf 'package main\n\nimport "core:fmt"\nimport "geo"\n\nmain :: proc() {\n\tgeo.init()\n\tfmt.println("teller", geo.add(20, 22), geo.label())\n}\n' > "$work/teller/cmd/main.odin"
publish teller v1
project tooled "tools {
    tool \"teller\" git=\"file://$work/teller\" tag=\"v1\"
}"
expect "a tool links a shared library" 0 "teller 42 GEO!" bash -c "cd '$work/tooled' && '$mead' -q install && '$mead' exec teller"

# A library cannot hide another compiled library inside it.
manifest outer
printf 'schema 1\npackage "outer"\ndependencies {\n    dependency %s\n}\ntargets {\n    target "outer" kind="static-library" path="src" {\n        abi bindings="bind" memory="none" {\n            exports "outer_x"\n        }\n    }\n}\n' "$(dep geo geo 'tag="v1" library="geo_static"')" > "$work/outer/meade.kdl"
printf 'package outer\n' > "$work/outer/src/outer.odin"
mkdir -p "$work/outer/bind" && printf 'package bind\n' > "$work/outer/bind/bind.odin"
publish outer v1
project nested "" "$(dep outer outer 'tag="v1" library="outer"')"
expect "nested compiled libraries are rejected" fail "depends on another compiled library" in_project nested install

check_abi() { # check_abi <name> <target body> <message>
	mkdir -p "$work/bad"
	printf 'schema 1\ntargets {\n    target "x" %s\n}\n' "$2" > "$work/bad/meade.kdl"
	expect "$1" fail "$3" bash -c "cd '$work/bad' && '$mead' tree"
}
check_abi "an abi needs exports" 'kind="static-library" path="a" { abi bindings="b" memory="none"; }' 'needs an `exports` node'
check_abi "an abi states who frees memory" 'kind="static-library" path="a" { abi bindings="b" { exports "x"; }; }' 'needs a `memory`'
check_abi "an init procedure must be exported" 'kind="static-library" path="a" { abi bindings="b" memory="none" init="go" { exports "x"; }; }' 'must also be listed in `exports`'
check_abi "exported names cannot reach the linker script" 'kind="shared-library" path="a" { abi bindings="b" memory="none" { exports "x; }"; }; }' "not a C identifier"
check_abi "executables have no abi" 'kind="executable" path="a" { abi bindings="b" memory="none" { exports "x"; }; }' "only library targets"

finish
