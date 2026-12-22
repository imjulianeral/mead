package mead

import "core:fmt"
import "core:os"
import "core:strings"

/*
Compiled artifacts: source-built tools and library targets with a binary
interface. Each one is built alone, in its own copy, from its own part of the
dependency graph, and published in the shared cache under a key made of
everything that can change the result.
*/

Compile_Unit :: struct {
	// Such as `tool "assetgen"`.
	label:      string,
	work_name:  string,
	source:     Locked_Source,
	// An existing checkout of the source, or empty to export it from the cache.
	source_dir: string,
	target:     Locked_Target,
	// Set for library targets.
	abi:        ^Library_Abi,
	imports:    []Locked_Import,
	nodes:      []Locked_Dependency,
	// Existing checkouts of nodes. The others are exported from the cache.
	node_dirs:  map[string]string,
	libraries:  []Built_Library,
	offline:    bool,
	on_failure: string,
}

Built_Library :: struct {
	dependency: string,
	target:     string,
	// The library file's name and location.
	file:       string,
	path:       string,
	shared:     bool,
	key:        string,
	// Whether `path` is the project's own installed copy, which needs no staging.
	installed:  bool,
}

target_kind :: proc(t: Locked_Target) -> Target_Kind {
	for name, kind in TARGET_KIND_NAMES {
		if name == t.kind {
			return kind
		}
	}
	die("%s: target %q has unknown kind %q", LOCK_FILE, t.name, t.kind)
}

// Where a library's file belongs below a deps/ directory.
library_dir :: proc(dependency, target: string) -> string {
	return join(".libs", dependency, target)
}

// The key covers every input that can change the built file.
artifact_key :: proc(tc: Toolchain, u: Compile_Unit) -> string {
	b := strings.builder_make()
	fmt.sbprintf(&b, "mead-tool-artifact-1\n%s\n%v\n%v\n", toolchain_fingerprint(tc), ODIN_OS, ODIN_ARCH)
	fmt.sbprintf(&b, "%s\n%s\n%s\n%s\n%s\n", u.source.git, u.source.object_format, u.source.commit, u.target.name, u.target.path)
	for f in u.target.flags {
		fmt.sbprintf(&b, "flag\x00%s\n", f)
	}
	strings.write_string(&b, "graph\x00\n")
	write_imports :: proc(b: ^strings.Builder, imports: []Locked_Import) {
		for e in imports {
			fmt.sbprintf(b, "import\x00%s\x00%s\x00%s\x00%s\n", e.name, e.dependency, e.package_path, e.library)
		}
	}
	write_imports(&b, u.imports)
	for n in u.nodes {
		fmt.sbprintf(&b, "dependency\x00%s\x00%s\x00%s\x00%s\x00%v\n", n.name, n.source.git, n.source.object_format, n.source.commit, n.author_manifest)
		write_imports(&b, n.imports)
	}
	for l in u.libraries {
		fmt.sbprintf(&b, "library\x00%s\x00%s\x00%s\n", l.dependency, l.target, l.key)
	}
	if u.abi != nil {
		fmt.sbprintf(&b, "abi\x00%s\x00%v\n", u.target.kind, u.abi^)
	}
	return sha256_hex(strings.to_string(b))
}

// Builds a unit into the shared artifact cache, or reuses a cached build.
// Returns the artifact directory, whose bin/ holds the result.
build_artifact :: proc(root: string, tc: Toolchain, u: Compile_Unit, key: string) -> string {
	artifact := join(cache_root(), "artifacts", key)
	lock := lock_acquire(strings.concatenate({artifact, ".lock"}))
	defer lock_release(lock)
	kind := target_kind(u.target)
	file := output_name(u.target.name, kind)
	if os.is_file(join(artifact, "bin", file)) {
		info("reusing cached build of %s (%s)", u.label, key[:12])
		return artifact
	}

	// Build in an isolated working copy so the build cannot modify cached or installed sources.
	work := join(root, ".mead", "build", u.work_name)
	remove_tree(work)
	view := Build_View{root = work, original = work, keep_deps = len(u.nodes) > 0}
	if u.source_dir != "" {
		copy_tree(work, u.source_dir)
		view.original = u.source_dir
	} else {
		export_source(u.label, u.source, work, u.offline)
	}
	if len(u.nodes) > 0 {
		deps_dir := join(work, "deps")
		if is_symlink(deps_dir) {
			die("%s: its repository contains a symlink named deps, where mead places its dependencies", u.label)
		}
		remove_tree(join(deps_dir, ".libs"))
		dirs: map[string]string
		for n in u.nodes {
			dest := join(deps_dir, n.name)
			dirs[n.name] = dest
			remove_tree(dest)
			if dir, ok := u.node_dirs[n.name]; ok {
				copy_tree(dest, dir)
			} else {
				export_source(n.name, n.source, dest, u.offline)
			}
		}
		check_packages(dirs, u.imports, u.nodes)
		place_libraries(work, u.libraries)
		rewrite_imports(&view, u.label, u.imports, u.nodes)
	}

	tmp := strings.concatenate({artifact, ".tmp-", unique_suffix()})
	make_dirs(join(tmp, "bin"))
	info("building %s", u.label)
	res := compile_target(tc, work, join(work, u.target.path), join(tmp, "bin", file), kind, u.target.flags, u.abi)
	output := map_diagnostics(&view, strings.concatenate({res.stdout, res.stderr}))
	if len(output) > 0 {
		fmt.eprint(output)
	}
	if !res.ok {
		remove_tree(tmp)
		die("building %s failed; %s", u.label, u.on_failure)
	}
	copy_shared_libraries(u.label, u.libraries, join(tmp, "bin"))
	if err := os.rename(tmp, artifact); err != nil {
		remove_tree(tmp)
		die("cannot publish the build of %s: %s", u.label, os.error_string(err))
	}
	remove_tree(work)
	return artifact
}

export_source :: proc(label: string, src: Locked_Source, dest: string, offline: bool) {
	repo, err := ensure_commit(src, offline)
	if err != "" {
		die("%s: %s", label, err)
	}
	if eerr := export_commit(repo, src.commit, dest); eerr != "" {
		die("%s: %s", label, eerr)
	}
}

// Copies library files into a build copy, where rewritten foreign imports expect them.
place_libraries :: proc(view_root: string, libraries: []Built_Library) {
	for l in libraries {
		dir := join(view_root, "deps", library_dir(l.dependency, l.target))
		make_dirs(dir)
		if err := os.copy_file(join(dir, l.file), l.path); err != nil {
			die("cannot copy %s: %s", l.path, os.error_string(err))
		}
	}
}

// Odin executables look for shared libraries in their own directory.
copy_shared_libraries :: proc(label: string, libraries: []Built_Library, bin_dir: string) {
	seen: map[string]string
	for l in libraries {
		if !l.shared {
			continue
		}
		if other, dup := seen[l.file]; dup {
			die("%s links two shared libraries named %s, from %q and %q", label, l.file, other, l.dependency)
		}
		seen[l.file] = l.dependency
		dest := join(bin_dir, l.file)
		// Replace instead of overwriting, because a running program may have the old file open.
		os.remove(dest)
		if err := os.copy_file(dest, l.path); err != nil {
			die("cannot copy %s: %s", l.path, os.error_string(err))
		}
	}
}

// Builds every library target that a graph links. `state` lets a project keep
// libraries that are already installed.
build_libraries :: proc(root: string, tc: Toolchain, nodes: []Locked_Dependency, node_dirs: map[string]string, state: ^State, offline: bool, on_failure: string) -> []Built_Library {
	out: [dynamic]Built_Library
	for &n in nodes {
		for &l in n.libraries {
			kind := target_kind(l.target)
			u := Compile_Unit {
				label      = fmt.aprintf("library %q of %q", l.target.name, n.name),
				work_name  = fmt.aprintf("library-%s-%s", n.name, l.target.name),
				source     = n.source,
				source_dir = node_dirs[n.name],
				target     = l.target,
				abi        = &l.abi,
				imports    = n.imports,
				nodes      = reachable_nodes(n.imports, nodes),
				node_dirs  = node_dirs,
				offline    = offline,
				on_failure = on_failure,
			}
			reject_nested_library :: proc(label: string, imports: []Locked_Import) {
				for e in imports {
					if e.library != "" {
						die("%s depends on another compiled library (%q); mead links compiled libraries only into the final program", label, e.library)
					}
				}
			}
			reject_nested_library(u.label, u.imports)
			for dep in u.nodes {
				reject_nested_library(u.label, dep.imports)
			}
			built := Built_Library {
				dependency = n.name,
				target     = l.target.name,
				file       = output_name(l.target.name, kind),
				shared     = kind == .Shared_Library,
				key        = artifact_key(tc, u),
			}
			built.path = join(root, "deps", library_dir(n.name, l.target.name), built.file)
			built.installed = state != nil && library_installed(state, built)
			if !built.installed {
				built.path = join(build_artifact(root, tc, u, built.key), "bin", built.file)
			}
			append(&out, built)
		}
	}
	return out[:]
}

@(private = "file")
library_installed :: proc(state: ^State, l: Built_Library) -> bool {
	for i in state.libraries {
		if i.dependency == l.dependency && i.target == l.target {
			return i.artifact_key == l.key && os.is_file(l.path)
		}
	}
	return false
}

reachable_nodes :: proc(imports: []Locked_Import, nodes: []Locked_Dependency) -> []Locked_Dependency {
	seen: map[string]bool
	visit :: proc(imports: []Locked_Import, nodes: []Locked_Dependency, seen: ^map[string]bool) {
		for e in imports {
			if !seen[e.dependency] {
				seen[e.dependency] = true
				visit(find_node(nodes, e.dependency).imports, nodes, seen)
			}
		}
	}
	visit(imports, nodes, &seen)
	out: [dynamic]Locked_Dependency
	for n in nodes {
		if seen[n.name] {
			append(&out, n)
		}
	}
	return out[:]
}

has_libraries :: proc(nodes: []Locked_Dependency) -> bool {
	for n in nodes {
		if len(n.libraries) > 0 {
			return true
		}
	}
	return false
}

/*
Compiles a target. A library with a binary interface exports exactly its
declared symbols. Everything else in it, including its copy of the Odin
runtime, becomes local, because an Odin program that links the library has a
runtime of its own with the same symbol names.
*/
compile_target :: proc(tc: Toolchain, cwd, package_dir, out: string, kind: Target_Kind, flags: []string, abi: ^Library_Abi) -> Run_Result {
	if abi == nil {
		return run_capture(compiler_command(tc, package_dir, out, kind, flags), cwd = cwd)
	}
	when ODIN_OS != .Linux {
		die("libraries with an `abi` are supported only on Linux so far")
	}
	symbols_file := ".mead-exports"
	cmd: [dynamic]string
	if kind == .Shared_Library {
		script := strings.concatenate({"{\n\tglobal:\n\t\t", strings.join(abi.exports, ";\n\t\t"), ";\n\tlocal: *;\n};\n"})
		write_file_atomic(join(cwd, symbols_file), script)
		linker_flags := strings.concatenate({"-Wl,--version-script=", symbols_file})
		rest: [dynamic]string
		for f in flags {
			if strings.has_prefix(f, "-extra-linker-flags:") {
				linker_flags = strings.concatenate({linker_flags, " ", strings.trim(f[len("-extra-linker-flags:"):], "\"")})
			} else {
				append(&rest, f)
			}
		}
		append(&cmd, ..compiler_command(tc, package_dir, out, kind, rest[:]))
		append(&cmd, strings.concatenate({"-extra-linker-flags:", linker_flags}))
		res := run_capture(cmd[:], cwd = cwd)
		os.remove(join(cwd, symbols_file))
		if !res.ok {
			return res
		}
		return check_exports(res, {"nm", "-D", "--defined-only", out}, abi)
	}

	raw := join(cwd, ".mead-raw.a")
	object := join(cwd, ".mead-library.o")
	defer {
		os.remove(raw)
		os.remove(object)
		os.remove(join(cwd, symbols_file))
	}
	os.remove(raw)
	append(&cmd, ..compiler_command(tc, package_dir, raw, kind, flags))
	append(&cmd, "-no-entry-point")
	res := run_capture(cmd[:], cwd = cwd)
	if !res.ok {
		return res
	}
	write_file_atomic(join(cwd, symbols_file), strings.concatenate({strings.join(abi.exports, "\n"), "\n"}))
	os.remove(out)
	steps := [][]string {
		// Section groups would let the final link drop sections that now belong to this object alone.
		{"ld", "-r", "--force-group-allocation", "--whole-archive", raw, "-o", object},
		{"objcopy", strings.concatenate({"--keep-global-symbols=", join(cwd, symbols_file)}), object},
		{"ar", "rcs", out, object},
	}
	for step in steps {
		sres := run_capture(step)
		if !sres.ok {
			sres.stdout = strings.concatenate({res.stdout, res.stderr, sres.stdout})
			return sres
		}
	}
	return check_exports(res, {"nm", "-g", "--defined-only", out}, abi)
}

// A symbol that is declared but not exported would only fail in a consumer's link.
@(private = "file")
check_exports :: proc(compiled: Run_Result, nm: []string, abi: ^Library_Abi) -> Run_Result {
	res := run_capture(nm)
	if !res.ok {
		return res
	}
	defined: map[string]bool
	for line in strings.split_lines(res.stdout) {
		fields := strings.fields(line)
		if len(fields) == 3 {
			defined[fields[2]] = true
		}
	}
	missing: [dynamic]string
	for e in abi.exports {
		if !defined[e] {
			append(&missing, e)
		}
	}
	if len(missing) == 0 {
		return compiled
	}
	out := compiled
	out.ok = false
	out.stderr = fmt.aprintf("%sthe `abi` lists symbols that the library does not export: %s\nDeclare each one with `@(export)` and the \"c\" calling convention.\n", out.stderr, strings.join(missing[:], ", "))
	return out
}
