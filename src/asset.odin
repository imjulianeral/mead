package mead

import "core:archive"
import _ "core:archive/tar"
import _ "core:archive/zip"
import "core:fmt"
import "core:os"
import "core:strings"

/*
Prebuilt tools. The author's manifest declares which release asset serves which
platform. The lockfile pins the release, the asset ID, and the SHA-256 digest of
its bytes, so a replaced asset cannot change a locked installation.
*/

@(private = "file")
MAX_EXTRACTED_SIZE :: 4 << 30

HOST_OS :: "linux" when ODIN_OS == .Linux else "macos" when ODIN_OS == .Darwin else "windows" when ODIN_OS == .Windows else "unknown"
HOST_ARCH :: "amd64" when ODIN_ARCH == .amd64 else "arm64" when ODIN_ARCH == .arm64 else "unknown"

host_has_libc :: proc(libc: string) -> bool {
	musl_arch := HOST_ARCH == "arm64" ? "aarch64" : "x86_64"
	if libc == "musl" {
		return os.exists(fmt.aprintf("/lib/ld-musl-%s.so.1", musl_arch))
	}
	return os.exists(HOST_ARCH == "arm64" ? "/lib/ld-linux-aarch64.so.1" : "/lib64/ld-linux-x86-64.so.2")
}

// Picks the asset that the author declares for this machine.
@(private = "file")
host_asset :: proc(name: string, assets: []Locked_Asset) -> ^Locked_Asset {
	platforms: [dynamic]string
	generic: ^Locked_Asset
	for &a in assets {
		c := a.contract
		append(&platforms, fmt.aprintf("%s/%s%s%s", c.os, c.arch, c.libc != "" ? "/" : "", c.libc))
		if c.os != HOST_OS || c.arch != HOST_ARCH {
			continue
		}
		if c.libc == "" {
			generic = &a
		} else if host_has_libc(c.libc) {
			return &a
		}
	}
	if generic == nil {
		die("tool %q has no release asset for this platform (%s/%s); its author declares: %s\nUse `distribution=\"build\"` to build it from source instead.", name, HOST_OS, HOST_ARCH, len(platforms) > 0 ? strings.join(platforms[:], ", ") : "none")
	}
	return generic
}

// Combines the author's asset declarations with the files of the selected release.
@(private = "file")
lock_assets :: proc(name: string, src: Locked_Source, target: ^Target) -> []Locked_Asset {
	if len(target.assets) == 0 {
		die("tool %q: the author's target %q declares no release assets; use `distribution=\"build\"` to build it from source", name, target.name)
	}
	gh, is_github := parse_github_url(src.git)
	if !is_github {
		die("tool %q: release assets need a GitHub origin", name)
	}
	tag := strings.trim_prefix(src.ref, "refs/tags/")
	release, err := github_release_by_tag(gh, tag)
	if err != "" {
		die("tool %q: %s", name, err)
	}
	if release.id != src.release_id {
		die("tool %q: release %q was replaced (locked release ID %d, now %d); run `mead update %s` to accept it", name, tag, src.release_id, release.id, name)
	}
	out: [dynamic]Locked_Asset
	outer: for a in target.assets {
		for f in release.assets {
			if f.name == a.name {
				append(&out, Locked_Asset{contract = a, id = f.id, digest = strings.to_lower(strings.trim_prefix(f.digest, "sha256:"))})
				continue outer
			}
		}
		if a.os == HOST_OS && a.arch == HOST_ARCH {
			die("tool %q: release %q has no asset named %q", name, tag, a.name)
		}
		warn("tool %q: release %q has no asset named %q (for %s/%s)", name, tag, a.name, a.os, a.arch)
	}
	return out[:]
}

// Returns verified asset bytes from the shared cache or from GitHub.
@(private = "file")
fetch_asset :: proc(name: string, src: Locked_Source, a: ^Locked_Asset, opts: Install_Options) -> string {
	if a.digest != "" {
		if data, ok := read_file(join(cache_root(), "assets", a.digest)); ok && sha256_hex(data) == a.digest {
			return data
		}
	} else if opts.locked {
		die("tool %q: %s has no digest for %s; run `mead install` without --locked on this platform first", name, LOCK_FILE, a.contract.name)
	}
	if opts.offline {
		die("tool %q: %s (asset %d) is not in the local cache, and --offline forbids network access", name, a.contract.name, a.id)
	}
	info("downloading %s", a.contract.name)
	gh, _ := parse_github_url(src.git)
	data, err := github_download_asset(gh, a.id)
	if err != "" {
		die("tool %q: cannot download %s (asset %d): %s", name, a.contract.name, a.id, err)
	}
	digest := sha256_hex(data)
	if a.digest != "" && a.digest != digest {
		die("tool %q: the bytes of %s changed (expected sha256 %s, got %s); nothing was installed", name, a.contract.name, a.digest, digest)
	}
	a.digest = digest
	write_file_atomic(join(cache_root(), "assets", digest), data)
	return data
}

prepare_asset_tool :: proc(root, staging: string, p: ^Planned_Tool, state: ^State, opts: Install_Options) {
	name := p.decl.name
	p.locked = Locked_Tool{name = name, source = p.source, distribution = p.decl.distribution}
	if p.previous != nil && !p.resolved {
		p.locked.target, p.locked.assets = p.previous.target, p.previous.assets
	} else {
		author, found, err := read_manifest_at(p.source, name, fmt.aprintf("tool %q", name), opts.offline)
		if err != "" {
			die("tool %q: %s", name, err)
		}
		target := tool_target(name, p.decl.target, &author, found)
		p.locked.target = lock_target(target^)
		p.locked.assets = lock_assets(name, p.source, target)
	}
	a := host_asset(name, p.locked.assets)
	p.executable = a.contract.entry != "" ? a.contract.entry : output_name(name, .Executable)

	bin := join(root, "deps", ".tools", name, "bin")
	key :: proc(a: ^Locked_Asset) -> string {
		return sha256_hex(fmt.aprintf("mead-tool-asset-1\n%s\n%s\n%s\n", a.contract.name, a.digest, a.contract.entry))
	}
	installed := find_installed_tool(state, name)
	if a.digest != "" && installed != nil && installed.artifact_key == key(a) && os.is_file(join(bin, p.executable)) {
		p.artifact_key = installed.artifact_key
		return
	}

	data := fetch_asset(name, p.source, a, opts)
	p.artifact_key = key(a)
	p.staged_bin = join(staging, "tools", name, "bin")
	make_dirs(p.staged_bin)
	exe := join(p.staged_bin, p.executable)
	if a.contract.entry == "" {
		if err := os.write_entire_file(exe, data); err != nil {
			die("tool %q: cannot write %s: %s", name, exe, os.error_string(err))
		}
	} else {
		extract_archive(name, a.contract.name, data, p.staged_bin)
		if !os.is_file(exe) {
			die("tool %q: %s contains no file named %q", name, a.contract.name, a.contract.entry)
		}
	}
	if err := os.chmod(exe, os.perm_number(0o755)); err != nil {
		die("tool %q: cannot make %s executable: %s", name, exe, os.error_string(err))
	}
	if len(a.contract.requires) > 0 {
		info("%s needs at run time: %s", name, strings.join(a.contract.requires, ", "))
	}
}

// Extracts an archive. Members that would leave the directory, and links that
// could, are errors.
@(private = "file")
extract_archive :: proc(tool, file, data, dir: string) {
	a, err := archive.open(transmute([]u8)data)
	if err != nil {
		die("tool %q: cannot read %s as an archive: %v", tool, file, err)
	}
	defer archive.close(&a)
	extractor, xerr := archive.extractor_create(dir, {max_total_size = MAX_EXTRACTED_SIZE})
	if xerr != nil {
		die("tool %q: cannot extract %s: %v", tool, file, xerr)
	}
	it := archive.iterator_create(&a)
	for fi in archive.iterate(&it) {
		if merr := archive.extract_current_to_dir(&extractor, &it, fi, fi.path); merr != nil {
			reason := fmt.aprint(merr)
			#partial switch e in merr {
			case archive.General_Error:
				#partial switch e {
				case .Unsafe_Path:        reason = "it would be written outside the installation directory"
				case .Skipped_Entry_Type: reason = "links and special files are not supported"
				}
			}
			die("tool %q: cannot extract %q from %s: %s", tool, fi.path, file, reason)
		}
	}
	if path, last := archive.iterator_error(&it); last != nil {
		die("tool %q: cannot read %q in %s: %v", tool, path, file, last)
	}
}
