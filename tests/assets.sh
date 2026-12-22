#!/usr/bin/env bash
# Release asset tests for mead against a fake GitHub API and local Git origins.
# Requires git, python3, and tar.
# Usage: tests/assets.sh [path-to-mead]
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
mead_path=${1:-}
. "$here/lib.sh"

os=$(uname -s | sed 's/Linux/linux/;s/Darwin/macos/')
arch=$(uname -m | sed 's/x86_64/amd64/;s/aarch64/arm64/')
other_arch=$([ "$arch" = amd64 ] && echo arm64 || echo amd64)

github="$work/github"
mkdir -p "$github/assets"
echo '{}' > "$github/releases.json"
python3 "$here/fake_github.py" "$github" &
server_pid=$!
for _ in $(seq 100); do [ -f "$github/port" ] && break; sleep 0.05; done
export MEAD_GITHUB_API="http://127.0.0.1:$(cat "$github/port")"
# Git reads the same "GitHub" repositories from this directory.
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.file://$work/.insteadOf" GIT_CONFIG_VALUE_0="https://github.com/acme/"
origin="https://github.com/acme/gen"
requests() { wc -l < "$github/requests.log"; }

# script <text>: a stand-in for a prebuilt executable.
script() { printf '#!/bin/sh\necho "%s $*"\n' "$1"; }

# release <repo> <release id> <tag> <prerelease> [<asset id> <asset name> <digest: yes|no>]...
# Adds a release whose assets are already in $github/assets.
release() {
	python3 - "$github" "$@" <<'PY'
import hashlib, json, sys
root, repo, rid, tag, pre, *rest = sys.argv[1:]
path = root + "/releases.json"
repos = json.load(open(path))
assets = []
for aid, name, digest in zip(rest[0::3], rest[1::3], rest[2::3]):
    data = open(f"{root}/assets/{aid}", "rb").read()
    assets.append({"id": int(aid), "name": name, "size": len(data), "browser_download_url": "http://unused.invalid/",
                   "digest": "sha256:" + hashlib.sha256(data).hexdigest() if digest == "yes" else None})
releases = [r for r in repos.get("acme/" + repo, []) if r["tag_name"] != tag]
repos["acme/" + repo] = [{"id": int(rid), "tag_name": tag, "name": tag, "draft": False, "prerelease": pre == "true", "assets": assets}] + releases
json.dump(repos, open(path, "w"))
PY
}
gen_manifest() { # gen_manifest <asset nodes>
	mkdir -p "$work/gen/cmd"
	printf 'schema 1\npackage "gen"\ntargets {\n    target "gen" kind="executable" path="cmd" {\n%s\n    }\n}\n' "$1" > "$work/gen/meade.kdl"
	printf 'package main\n\nimport "core:fmt"\n\nmain :: proc() {\n\tfmt.println("built from source")\n}\n' > "$work/gen/cmd/main.odin"
}
tooled() { # tooled <project> <selector and properties>
	project "$1" "tools {
    tool \"gen\" git=\"$origin\" $2
}"
}

# v1.0.0: a bare executable.
gen_manifest "asset \"gen-$os-$arch\" os=\"$os\" arch=\"$arch\"
asset \"gen-$os-$other_arch\" os=\"$os\" arch=\"$other_arch\""
publish gen v1.0.0
script "gen 1.0.0" > "$github/assets/11"
script "wrong machine" > "$github/assets/12"
release gen 1 v1.0.0 false 11 "gen-$os-$arch" yes 12 "gen-$os-$other_arch" yes
tooled app 'release="v1.0.0" distribution="asset"'
expect "an asset tool installs without a compiler" 0 "downloading gen-$os-$arch" env MEAD_ODIN=/nonexistent bash -c "cd '$work/app' && '$mead' install"
expect "exec runs the downloaded tool" 0 "gen 1.0.0 a b" in_project app exec gen -- a b
expect "the lockfile records IDs and digests for every platform" 0 "$(sha256sum "$github/assets/12" | cut -d ' ' -f 1)" cat "$work/app/mead.lock"
before=$(requests)
expect "reinstalling is a no-op" 0 "" in_project app install
rm -rf "$work/app/deps" "$work/app/.mead"
expect "offline installs use the asset cache" 0 "" in_project app install --locked --offline
expect "locked installs send no requests" 0 "$before" requests
expect "versions describes asset contracts" 0 "target gen for $os/$arch" "$mead" versions "$origin"

# Changed and missing bytes
rm -rf "$work/app/deps" "$work/app/.mead" "$MEAD_CACHE_DIR/assets"
expect "offline installs fail without the asset" fail "--offline forbids network access" in_project app install --offline
script "tampered" > "$github/assets/11"
expect "changed bytes are rejected" fail "the bytes of gen-$os-$arch changed" in_project app install
expect "a rejected asset is not installed" 0 "" test ! -e "$work/app/deps/.tools/gen"
script "gen 1.0.0" > "$github/assets/11"
expect "the original bytes install again" 0 "" in_project app install
mkdir -p "$work/elsewhere" && mv "$work/app" "$work/elsewhere/app"
expect "exec works after the project moves" 0 "gen 1.0.0" bash -c "cd '$work/elsewhere/app' && '$mead' exec gen"
mv "$work/elsewhere/app" "$work/app"
cp "$github/assets/11" "$github/assets/13"
release gen 1 v1.0.0 false 13 "gen-$os-$arch" yes
rm -rf "$work/app/deps" "$work/app/.mead" "$MEAD_CACHE_DIR/assets"
expect "a replaced asset is missing by ID" fail "(asset 11): the locked asset no longer exists" in_project app install

# v1.9.0 and v1.10.0: archives with data files, selected by range. GitHub reports no digest.
for v in 1.9.0 1.10.0; do
	mkdir -p "$work/pack/gen/bin" "$work/pack/gen/share"
	printf '#!/bin/sh\necho "gen %s $(cat "$(dirname "$0")/../share/data")"\n' "$v" > "$work/pack/gen/bin/gen"
	echo "with data" > "$work/pack/gen/share/data"
	chmod +x "$work/pack/gen/bin/gen"
	id=$([ $v = 1.9.0 ] && echo 21 || echo 22)
	tar -czf "$github/assets/$id" -C "$work/pack" gen
	gen_manifest "asset \"gen.tar.gz\" os=\"$os\" arch=\"$arch\" entry=\"gen/bin/gen\" {
    requires \"a POSIX shell\"
}"
	publish gen "v$v"
	release gen "$id" "v$v" false "$id" gen.tar.gz no
done
publish gen v1.11.0 # a tag without a release
publish gen v1.12.0
release gen 30 v1.12.0 true
tooled ranged 'version=">=1.0.0,<2.0.0" version-source="releases" distribution="asset"'
expect "a range selects from releases, not tags" 0 "refs/tags/v1.10.0" loud ranged install
expect "an archive keeps files beside its executable" 0 "gen 1.10.0 with data" in_project ranged exec gen
expect "a missing digest is computed and locked" 0 "$(sha256sum "$github/assets/22" | cut -d ' ' -f 1)" cat "$work/ranged/mead.lock"
tooled ranged 'version=">=1.0.0,<2.0.0" version-source="releases" prereleases=#true distribution="asset"'
expect "prereleases=#true admits releases marked as prereleases" fail 'release "v1.12.0" has no asset named "gen.tar.gz"' in_project ranged update gen
tooled ranged 'version="=1.9.0" version-source="releases" distribution="asset"'
expect "requirements are shown" 0 "gen needs at run time: a POSIX shell" loud ranged update gen
expect "the update replaced the tool" 0 "gen 1.9.0" in_project ranged exec gen

# Unsafe and unusable archives
unsafe() { # unsafe <name> <python tar statements> <message>
	unsafe_id=$((${unsafe_id:-40} + 1))
	python3 - "$github/assets/$unsafe_id" "$2" <<'PY'
import io, sys, tarfile
with tarfile.open(sys.argv[1], "w:gz") as t:
    def add(name, data=b"x", **kw):
        i = tarfile.TarInfo(name)
        i.size = len(data)
        for k, v in kw.items():
            setattr(i, k, v)
        t.addfile(i, io.BytesIO(data))
    exec(sys.argv[2])
PY
	release gen "$unsafe_id" v1.9.0 false "$unsafe_id" gen.tar.gz yes
	tooled "unsafe$unsafe_id" 'release="v1.9.0" distribution="asset"'
	expect "$1" fail "$3" in_project "unsafe$unsafe_id" install
}
unsafe "an archive cannot escape with .." 'add("../escaped")' "outside the installation directory"
unsafe "an archive cannot use absolute paths" 'add("/tmp/mead-escaped")' "outside the installation directory"
unsafe "an archive cannot contain links" 'add("gen/link", b"", type=tarfile.SYMTYPE, linkname="/etc")' "links and special files are not supported"
unsafe "an archive must contain its entry" 'add("other")' 'contains no file named "gen/bin/gen"'
expect "nothing escaped" 0 "" bash -c "test ! -e /tmp/mead-escaped && ! find '$work' -name escaped | grep -q ."

# Platform contracts
gen_manifest "asset \"gen-other\" os=\"$os\" arch=\"$other_arch\""
publish gen v3.0.0
release gen 50 v3.0.0 false 12 gen-other yes
tooled foreign 'release="v3.0.0" distribution="asset"'
expect "a target mismatch fails with the declared platforms" fail "no release asset for this platform ($os/$arch); its author declares: $os/$other_arch" in_project foreign install
expect "a mismatch does not fall back to a source build" 0 "" test ! -e "$work/foreign/deps"
if [ "$os" = linux ]; then
	missing=$([ -e "/lib/ld-musl-$(uname -m).so.1" ] && echo glibc || echo musl)
	gen_manifest "asset \"gen-libc\" os=\"linux\" arch=\"$arch\" libc=\"$missing\""
	publish gen v3.1.0
	release gen 51 v3.1.0 false 11 gen-libc yes
	tooled libc 'release="v3.1.0" distribution="asset"'
	if [ "$missing" = musl ] || [ ! -e /lib64/ld-linux-x86-64.so.2 ]; then
		expect "a libc mismatch fails" fail "linux/$arch/$missing" in_project libc install
	fi
fi
tooled source 'release="v1.0.0"'
expect "a source build stays available" 0 "built from source" bash -c "cd '$work/source' && '$mead' -q install && '$mead' exec gen"
tooled source 'release="v1.0.0" distribution="asset"'
expect "switching distributions needs an update" fail "mead update gen" in_project source install
expect "a switched tool drops its source" 0 "" bash -c "cd '$work/source' && '$mead' -q update gen && test ! -e deps/.tools/gen/source"
tooled tagged 'tag="v1.0.0" distribution="asset"'
expect "an asset needs a release selector" fail "needs a GitHub release" in_project tagged install

finish
