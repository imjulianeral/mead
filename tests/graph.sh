#!/usr/bin/env bash
# Dependency graph tests for mead with local Git origins. Requires git, odin, python3, and flock.
# Usage: tests/graph.sh [path-to-mead]
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
mead_path=${1:-}
. "$here/lib.sh"

# A diamond: app -> left -> base, app -> right -> base. Each author names base differently.
manifest base
printf 'package base\n\nToken :: struct {\n\tid: int,\n}\nVERSION :: "1"\n' > "$work/base/src/base.odin"
publish base v1
git_in base tag v1-same
printf 'package base\n\nToken :: struct {\n\tid: int,\n}\nVERSION :: "2"\n' > "$work/base/src/base.odin"
publish base v2

manifest left "$(dep base base 'tag="v1"')"
printf 'package left\n\nimport "base"\n\nmake_token :: proc() -> base.Token {\n\treturn {7}\n}\n' > "$work/left/src/left.odin"
publish left v1
manifest right "$(dep foundation base 'tag="v1-same"')"
printf 'package right\n\nimport "foundation"\n\nread :: proc(t: foundation.Token) -> (int, string) {\n\treturn t.id, foundation.VERSION\n}\n' > "$work/right/src/right.odin"
publish right v1

project app "" "$(dep left left 'tag="v1"')" "$(dep right right 'tag="v1"')"
printf 'package main\n\nimport "core:fmt"\nimport "left"\nimport "right"\n\nmain :: proc() {\n\tfmt.println(right.read(left.make_token()))\n}\n' > "$work/app/src/main.odin"
expect "install follows author manifests" 0 "installed 3 dependencies" loud app install
expect "a diamond shares one package identity" 0 "7 1" in_project app run app
expect "a diamond installs one copy" 0 "" bash -c "test -d '$work/app/deps/base' && test ! -e '$work/app/deps/foundation'"
expect "tree shows transitive dependencies" 0 "│   └── base  file://$work/base  tag=v1 -> $(commit_of base v1 | cut -c1-12)  path=src" in_project app tree
expect "tree shows each author's own name" 0 "    └── foundation  " in_project app tree
cp "$work/app/mead.lock" "$work/lock.bak"
expect "reinstalling is a no-op" 0 "" in_project app install --locked --offline
expect "reinstalling keeps the lockfile" 0 "" cmp "$work/app/mead.lock" "$work/lock.bak"
rm -rf "$work/app/deps" "$work/app/.mead"
expect "a fresh checkout installs from the lock and cache" 0 "" in_project app install --locked --offline
expect "a fresh checkout builds" 0 "7 1" in_project app run app
cp "$work/app/src/main.odin" "$work/main.bak"
printf 'package main\n\nimport "base"\n\nmain :: proc() {\n\t_ = base.VERSION\n}\n' > "$work/app/src/main.odin"
expect "the project cannot import undeclared transitive names" fail "" in_project app build app
cp "$work/main.bak" "$work/app/src/main.odin"

# Version 1 lockfiles
python3 - "$work/app/mead.lock" <<'PY'
import json, sys
path = sys.argv[1]
lock = json.load(open(path))
nodes = {n["name"]: n for n in lock["dependencies"]}
old = {"version": 1, "manifest_hash": lock["manifest_hash"], "dependencies": [], "tools": []}
for e in lock["imports"]:
    n = nodes[e["dependency"]]
    old["dependencies"].append({"name": e["name"], "source": n["source"], "requested_path": "", "package_path": e["package_path"], "author_manifest": True, "dependencies": ["base"]})
json.dump(old, open(path, "w"))
PY
# Move the tag, so that only the lockfile still names the old commit.
git_in left commit -q --allow-empty -m moved
git_in left tag -f v1 >/dev/null
expect "build asks to upgrade a version 1 lockfile" fail "older mead" in_project app build app
expect "--locked refuses dependencies missing from a version 1 lockfile" fail "the project -> left -> base is not in mead.lock" in_project app install --locked
expect "install upgrades a version 1 lockfile" 0 "" in_project app install
expect "the upgrade keeps locked commits" 0 "" cmp "$work/app/mead.lock" "$work/lock.bak"

# Conflicts and overrides
manifest right2 "$(dep base base 'tag="v2"')"
printf 'package right2\n\nimport "base"\n\nread :: proc(t: base.Token) -> (int, string) {\n\treturn t.id, base.VERSION\n}\n' > "$work/right2/src/right2.odin"
publish right2 v1
project clash "" "$(dep left left 'tag="v1"')" "$(dep right right2 'tag="v1"')"
cp "$work/app/src/main.odin" "$work/clash/src/main.odin"
expect "a conflict is rejected" fail "conflicting revisions of file://$work/base" in_project clash install
expect "a conflict shows the first route" fail "the project -> left -> base  tag=v1 -> $(commit_of base v1 | cut -c1-12)" in_project clash install
expect "a conflict shows the second route" fail "the project -> right -> base  tag=v2 -> $(commit_of base v2 | cut -c1-12)" in_project clash install
expect "a rejected graph writes nothing" 0 "" bash -c "test ! -e '$work/clash/mead.lock' && test ! -e '$work/clash/deps'"

override="overrides {
    override \"file://$work/base\" tag=\"v2\"
}"
project clash "$override" "$(dep left left 'tag="v1"')" "$(dep right right2 'tag="v1"')"
expect "an override settles a conflict" 0 "" in_project clash install
expect "the overridden revision is built" 0 "7 2" in_project clash run app
expect "tree marks overrides" 0 "(override)" in_project clash tree
expect "an unchanged override installs offline" 0 "" in_project clash install --locked --offline

cp -r "$work/base" "$work/fork"
sed -i 's/VERSION :: "2"/VERSION :: "fork"/' "$work/fork/src/base.odin"
publish fork v3
project clash "overrides {
    override \"file://$work/base\" git=\"file://$work/fork\" tag=\"v3\"
}" "$(dep left left 'tag="v1"')" "$(dep right right2 'tag="v1"')"
expect "--locked rejects a changed override" fail "changed since mead.lock" in_project clash install --locked
expect "build notices a changed override" fail "overrides changed" in_project clash build app
expect "an override can select a fork" 0 "" in_project clash install
expect "the fork is built" 0 "7 fork" in_project clash run app
project clash "overrides {
    override \"file://$work/base\" tag=\"v2\"
    override \"file://$work/nowhere\" tag=\"v2\"
}" "$(dep left left 'tag="v1"')" "$(dep right right2 'tag="v1"')"
expect "an unused override is reported" 0 "matches no dependency" loud clash install

# Updates
manifest moving "$(dep trunk base 'branch="main"')"
printf 'package moving\n\nimport "trunk"\n\nV :: trunk.VERSION\n' > "$work/moving/src/moving.odin"
publish moving v1
project branchy "" "$(dep moving moving 'tag="v1"')"
printf 'package main\n\nimport "core:fmt"\nimport "moving"\n\nmain :: proc() {\n\tfmt.println(moving.V)\n}\n' > "$work/branchy/src/main.odin"
in_project branchy install
sed -i 's/VERSION :: "2"/VERSION :: "3"/' "$work/base/src/base.odin"
publish base v3
expect "a moved transitive branch stays locked" 0 "$(commit_of base v2)" bash -c "cd '$work/branchy' && '$mead' -q install && cat mead.lock"
expect "update accepts a transitive name" 0 "updated trunk" loud branchy update trunk
expect "the updated transitive dependency is built" 0 "3" in_project branchy run app
expect "update rejects unknown names" fail 'named "nothing"' in_project branchy update nothing

project branchy ""
printf 'package main\nmain :: proc() {}\n' > "$work/branchy/src/main.odin"
expect "dropping a dependency removes its graph" 0 "" bash -c "cd '$work/branchy' && '$mead' -q install && test ! -e deps/moving && test ! -e deps/trunk"

# Cycles
manifest ring_a
publish ring_a v0
manifest ring_b "$(dep ring_a ring_a 'tag="v1"')"
publish ring_b v1
manifest ring_a "$(dep ring_b ring_b 'tag="v1"')"
publish ring_a v1
project cyclic "" "$(dep ring_a ring_a 'tag="v1"')"
expect "a cycle is rejected with its route" fail "dependency cycle: the project -> ring_a -> ring_b -> ring_a" in_project cyclic install
project cyclic "" "$(dep ring_a ring_a 'tag="v1"')" "$(dep ring_b ring_b 'tag="v1"')"
expect "a cycle between direct dependencies is rejected" fail "dependency cycle: the project -> ring_a -> ring_b -> ring_a" in_project cyclic install

# Name collisions
manifest other
printf 'package other\n\nNAME :: "other"\n' > "$work/other/src/other.odin"
publish other v1
manifest uses_other "$(dep base other 'tag="v1"')"
printf 'package uses_other\n\nimport "base"\n\nNAME :: base.NAME\n' > "$work/uses_other/src/uses_other.odin"
publish uses_other v1
project names "" "$(dep left left 'tag="v1"')" "$(dep uses_other uses_other 'tag="v1"')"
expect "a name for two repositories is rejected" fail 'dependency name "base" refers to two repositories' in_project names install
project names "" "$(dep left left 'tag="v1"')" "$(dep uses_other uses_other 'tag="v1"')" "$(dep second other 'tag="v1"')"
printf 'package main\n\nimport "core:fmt"\nimport "left"\nimport "uses_other"\nimport "second"\n\nmain :: proc() {\n\tfmt.println(left.make_token().id, uses_other.NAME, second.NAME)\n}\n' > "$work/names/src/main.odin"
expect "a project declaration renames a colliding repository" 0 "" in_project names install
expect "each author's name resolves in its own scope" 0 "7 other other" in_project names run app

# Tools have separate graphs
mkdir -p "$work/gen/cmd"
gen_manifest() {
	printf 'schema 1\npackage "gen"\ndependencies {\n    dependency %s\n}\ntargets {\n    target "gen" kind="executable" path="cmd" {\n        flags "-o:minimal"\n    }\n}\n' "$1" > "$work/gen/meade.kdl"
}
gen_manifest "$(dep core_lib base 'tag="v2"')"
printf 'package main\n\nimport "core:fmt"\nimport "core_lib"\n\nmain :: proc() {\n\tfmt.println("gen uses", core_lib.VERSION)\n}\n' > "$work/gen/cmd/main.odin"
publish gen v1
project tooled "tools {
    tool \"gen\" git=\"file://$work/gen\" tag=\"v1\"
}" "$(dep left left 'tag="v1"')"
expect "a tool with dependencies installs" 0 "" in_project tooled install
expect "a tool can use another revision than the project" 0 "gen uses 2" in_project tooled exec gen
expect "the project keeps its own revision" 0 "$(commit_of base v1)" git -C "$work/base" rev-parse "$(python3 -c "import json;print([d for d in json.load(open('$work/tooled/mead.lock'))['dependencies'] if d['name']=='base'][0]['source']['commit'])")"
expect "tree shows a tool's graph" 0 "    └── core_lib" in_project tooled tree
expect "an installed tool graph is locked" 0 "" in_project tooled install --locked --offline
gen_manifest "$(dep core_lib base 'tag="v3"')"
publish gen v2
sed -i 's/gen" tag="v1"/gen" tag="v2"/' "$work/tooled/meade.kdl"
expect "a tool update follows its new graph" 0 "" in_project tooled update gen
expect "the updated tool uses the new dependency" 0 "gen uses 3" in_project tooled exec gen
sed -i 's/gen uses/EDITED/' "$work/tooled/deps/.tools/gen/source/cmd/main.odin"
rm -rf "$work/cache/artifacts" "$work/tooled/deps/.tools/gen/bin"
expect "a tool is rebuilt from its commit, not from edited files" 0 "" in_project tooled install --locked --offline
expect "edited tool sources never reach the shared cache" 0 "gen uses 3" in_project tooled exec gen
printf 'package main\n\nimport "core_lib"\n\nmain :: proc() {\n\tx := core_lib.MISSING\n}\n' > "$work/gen/cmd/main.odin"
publish gen v3
sed -i 's/gen" tag="v2"/gen" tag="v3"/' "$work/tooled/meade.kdl"
expect "tool diagnostics name the original source" fail "cmd/main.odin(6:" in_project tooled update gen
expect "a failed tool graph build keeps the tool" 0 "gen uses 3" in_project tooled exec gen

# Commands that waited for the project lock follow what the other command wrote

# behind_lock <project> <replacement> <file> <mead arguments...>: runs mead while another
# process holds the project lock, and replaces a project file before that process lets go.
behind_lock() {
	local dir="$work/$1" replacement=$2 file=$3 pid
	shift 3
	exec 9> "$dir/.mead/project.lock"
	flock 9
	(cd "$dir" && exec "$mead" "$@") > "$work/waiting.log" 2>&1 9>&- &
	pid=$!
	for _ in $(seq 100); do
		grep -q "waiting for lock" "$work/waiting.log" && break
		sleep 0.1
	done
	cp "$replacement" "$dir/$file"
	exec 9>&-
	wait "$pid"
}
manifest race
printf 'package race\n\nVALUE :: 1\n' > "$work/race/src/race.odin"
publish race v1
project waiting "" "$(dep race race 'branch="main"')"
printf 'package main\n\nimport "core:fmt"\nimport "race"\n\nmain :: proc() {\n\tfmt.println("race", race.VALUE)\n}\n' > "$work/waiting/src/main.odin"
in_project waiting install
printf 'package race\n\nVALUE :: 2\n' > "$work/race/src/race.odin"
publish race v2
cp -r "$work/waiting" "$work/updated"
in_project updated update race
behind_lock waiting "$work/updated/mead.lock" mead.lock install
expect "an install that waited succeeds" 0 "" test $? = 0
expect "an install waits for the project lock" 0 "waiting for lock" cat "$work/waiting.log"
expect "an install that waited keeps the other update" 0 "" cmp "$work/waiting/mead.lock" "$work/updated/mead.lock"
expect "an install that waited installs the other update" 0 "race 2" in_project waiting run app
sed 's|^dependencies {|&\n    dependency "right" git="file://'"$work"'/right" tag="v1"|' "$work/waiting/meade.kdl" > "$work/other.kdl"
behind_lock waiting "$work/other.kdl" meade.kdl add "file://$work/base" --as base --tag v1
expect "an add that waited succeeds" 0 "" test $? = 0
expect "an add that waited keeps the other declaration" 0 "3" grep -c "^    dependency " "$work/waiting/meade.kdl"

# A publication that stops halfway. Root ignores permissions, so the failure needs another user.
if [ "$(id -u)" = 0 ]; then
	echo "skip cases with an interrupted publication (running as root)"
else
	git_in race branch stable v1
	git_in gen branch stable v1
	project cut "tools {
    tool \"gen\" git=\"file://$work/gen\" branch=\"stable\"
}" "$(dep race race 'branch="stable"')"
	cp "$work/waiting/src/main.odin" "$work/cut/src/main.odin"
	in_project cut install
	cp "$work/cut/mead.lock" "$work/cut.lock"
	git_in race branch -qf stable v2
	git_in gen branch -qf stable v2
	chmod a-w "$work/cut"
	expect "an update that cannot write the lockfile fails" fail "cannot write" in_project cut update
	chmod u+w "$work/cut"
	expect "a failed update keeps the lockfile" 0 "" cmp "$work/cut/mead.lock" "$work/cut.lock"
	expect "an install after a failed update succeeds" 0 "" in_project cut install --locked --offline
	expect "an install after a failed update restores the locked dependency" 0 "race 1" in_project cut run app
	expect "an install after a failed update restores the locked tool" 0 "gen uses 2" in_project cut exec gen
fi

# Lockfiles are untrusted input
sed 's|"name": "left"|"name": "../left"|' "$work/lock.bak" > "$work/app/mead.lock"
expect "a lockfile cannot name paths outside deps" fail "invalid dependency name" in_project app install

# So is anything a repository ships at the paths that mead manages
project hostile ""
mkdir -p "$work/hostile/.mead" "$work/victim"
echo keep > "$work/victim/file"
printf '{"version": 1, "project_root": "%s", "dependencies": [{"name": "../../victim"}]}\n' "$work/hostile" > "$work/hostile/.mead/state.json"
expect "a state file cannot name paths outside deps" 0 "ignoring invalid" in_project hostile install
expect "a directory outside the project survives" 0 "keep" cat "$work/victim/file"
for link in .mead deps deps/.tools; do
	name=linked_$(basename "$link" | tr -d .)
	project "$name" "" "$(dep left left 'tag="v1"')"
	mkdir -p "$work/$name-target/left" "$(dirname "$work/$name/$link")"
	echo keep > "$work/$name-target/left/file"
	ln -s "$work/$name-target" "$work/$name/$link"
	expect "install refuses a linked $link" fail "is a symbolic link" in_project "$name" install
	expect "the target of a linked $link is unchanged" 0 "./left ./left/file" bash -c "cd '$work/$name-target' && find . -mindepth 1 | sort | xargs"
done

finish
