# Shared helpers for mead's end-to-end tests. Source it after setting `here`.
# It creates $work, isolates the cache, and removes both on exit.
mead=$(realpath "${mead_path:-$here/../build/mead}")
work=$(mktemp -d "${TMPDIR:-/tmp}/mead-test.XXXXXX")
server_pid=""
cleanup() {
	[ -n "$server_pid" ] && kill "$server_pid" 2>/dev/null
	rm -rf "$work"
}
trap cleanup EXIT
export MEAD_CACHE_DIR="$work/cache"
unset GITHUB_TOKEN GH_TOKEN
passed=0
failed=0

pass() { passed=$((passed + 1)); echo "ok   $1"; }
fail() { failed=$((failed + 1)); echo "FAIL $1"; [ -n "${2:-}" ] && echo "$2" | sed 's/^/     /'; }

# expect <name> <expected exit: 0|fail> <substring or ""> <command...>
expect() {
	local name=$1 want=$2 needle=$3
	shift 3
	local out code
	out=$("$@" 2>&1)
	code=$?
	if [ "$want" = 0 ] && [ $code -ne 0 ]; then fail "$name" "exit $code: $out"; return; fi
	if [ "$want" = fail ] && [ $code -eq 0 ]; then fail "$name" "unexpected success: $out"; return; fi
	if [ -n "$needle" ] && [[ "$out" != *"$needle"* ]]; then fail "$name" "missing '$needle' in: $out"; return; fi
	pass "$name"
}

git_in() { git -C "$work/$1" -c user.email=t@e.invalid -c user.name=t -c commit.gpgsign=false -c tag.gpgsign=false "${@:2}"; }
commit_of() { git -C "$work/$1" rev-parse "$2^{commit}"; }

# publish <repo> <tag>: commits the working tree and tags it.
publish() {
	[ -d "$work/$1/.git" ] || git init -q -b main "$work/$1"
	git_in "$1" add -A
	git_in "$1" commit -q --allow-empty -m "$2"
	git_in "$1" tag "$2"
}
# manifest <repo> [declaration...]: writes an author manifest.
manifest() {
	local repo=$1 d
	shift
	mkdir -p "$work/$repo/src"
	{
		printf 'schema 1\npackage "%s" path="src"\ndependencies {\n' "$repo"
		for d in "$@"; do printf '    dependency %s\n' "$d"; done
		printf '}\n'
	} > "$work/$repo/meade.kdl"
}
dep() { printf '"%s" git="file://%s/%s" %s' "$1" "$work" "$2" "$3"; }

# project <name> <extra top-level KDL> [declaration...]: writes a consumer project.
project() {
	local name=$1 extra=$2 d
	shift 2
	mkdir -p "$work/$name/src"
	{
		printf 'schema 1\npackage "%s"\ndependencies {\n' "$name"
		for d in "$@"; do printf '    dependency %s\n' "$d"; done
		printf '}\n%s\ntargets {\n    target "app" kind="executable" path="src" {\n        flags "-o:minimal"\n    }\n}\n' "$extra"
	} > "$work/$name/meade.kdl"
	[ -f "$work/$name/src/main.odin" ] || printf 'package main\nmain :: proc() {}\n' > "$work/$name/src/main.odin"
}
in_project() { (cd "$work/$1" && "$mead" -q "${@:2}"); }
loud() { (cd "$work/$1" && "$mead" "${@:2}"); }

finish() {
	echo
	echo "$passed passed, $failed failed"
	[ $failed -eq 0 ]
}
