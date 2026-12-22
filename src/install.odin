package mead

import "core:fmt"
import "core:os"
import "core:strings"

Install_Options :: struct {
	locked:     bool,
	offline:    bool,
	// Names whose selections are resolved again.
	update:     []string,
	update_all: bool,
}

Planned_Tool :: struct {
	decl:          Tool,
	source:        Locked_Source,
	previous:      ^Locked_Tool,
	resolved:      bool,
	staged_source: string,
	staged_bin:    string,
	artifact_key:  string,
	executable:    string,
	graph:         Graph,
	locked:        Locked_Tool,
}

declaration_matches :: proc(d: Dependency, e: Locked_Import) -> bool {
	return d.git == e.git && selector_matches(d.selector, e.selector) && d.path == e.requested_path && d.library == e.library
}

@(private = "file")
wants_update :: proc(opts: Install_Options, name: string) -> bool {
	if opts.update_all {
		return true
	}
	for n in opts.update {
		if n == name {
			return true
		}
	}
	return false
}

report_resolution :: proc(name: string, previous: ^Locked_Source, src: Locked_Source) {
	ref := src.ref != "" ? src.ref : "exact commit"
	if previous == nil {
		info("resolved %s: %s %s -> %s%s", name, src.selector.kind, src.selector.value, short_commit(src.commit), src.selector.kind == "version" ? fmt.aprintf(" (%s)", src.ref) : "")
	} else if previous.commit == src.commit {
		info("%s is unchanged at %s (%s)", name, short_commit(src.commit), ref)
	} else {
		info("updated %s: %s -> %s (%s)", name, short_commit(previous.commit), short_commit(src.commit), ref)
	}
}

install :: proc(opts: Install_Options) {
	root := find_project_root()
	// Read the project only under its lock. A command that waited for another one
	// would otherwise undo its changes.
	project_lock := lock_project(root)
	defer lock_release(project_lock)
	m := load_manifest(join(root, MANIFEST_FILE))
	lock, has_lock := load_lockfile(root)
	hash := manifest_hash(m)
	if opts.locked {
		if !has_lock {
			die("--locked needs an existing mead.lock")
		}
		if lock.manifest_hash != hash {
			die("meade.kdl changed since mead.lock was written; run `mead install` without --locked, or `mead update <name>`")
		}
	}

	tmp_root := join(root, ".mead", "tmp")
	remove_tree(tmp_root)
	staging := join(tmp_root, unique_suffix())
	make_dirs(staging)
	state := load_state(root)

	// Resolve the graph. Locked identities are reused unless an update asks otherwise.
	for d in m.dependencies {
		e := find_import(lock.imports, d.name)
		if e != nil && !wants_update(opts, d.name) && !declaration_matches(d, e^) {
			die("the declaration of %q in meade.kdl differs from mead.lock; run `mead update %s` to resolve it again", d.name, d.name)
		}
	}
	overrides := overrides_to_locked(m)
	graph := resolve_graph({
		owner = "the project",
		is_project = true,
		dependencies = m.dependencies[:],
		overrides = overrides,
		prev_imports = lock.imports,
		prev_nodes = lock.dependencies,
		prev_overrides = lock.overrides,
		prev_has_graph = lock.version == LOCK_VERSION,
		refresh = origins_to_refresh(opts, &m, overrides, &lock),
		refresh_all = opts.update_all,
		locked = opts.locked,
		offline = opts.offline,
		install_root = root,
		state = &state,
	})
	nodes := graph_nodes(graph)
	tools: [dynamic]Planned_Tool
	for t in m.tools {
		p := Planned_Tool{decl = t}
		if has_lock {
			p.previous = find_locked_tool(&lock, t.name)
		}
		if p.previous != nil && !wants_update(opts, t.name) {
			prev := p.previous
			if prev.source.git != t.git || !selector_matches(t.selector, prev.source.selector) || prev.distribution != t.distribution || prev.target.name != t.target {
				die("the declaration of tool %q in meade.kdl differs from mead.lock; run `mead update %s` to resolve it again", t.name, t.name)
			}
			p.source = prev.source
		} else {
			if opts.offline {
				die("tool %q is not locked, and --offline forbids resolving it", t.name)
			}
			src, err := resolve_selector(t.git, t.selector)
			if err != "" {
				die("tool %s: %s", t.name, err)
			}
			p.source = src
			p.resolved = true
			report_resolution(t.name, p.previous != nil ? &p.previous.source : nil, src)
		}
		append(&tools, p)
	}

	// Fetch and stage dependency sources.
	staged := make([]string, len(nodes))
	for n, i in nodes {
		staged[i] = stage_dependency(root, staging, n, &state, opts.offline)
	}
	source_dirs: map[string]string
	for n, i in nodes {
		source_dirs[n.name] = staged[i] != "" ? staged[i] : join(root, "deps", n.name)
	}
	check_packages(source_dirs, graph.imports, nodes)
	tc: Toolchain
	needs_compiler := has_libraries(nodes)
	for p in tools {
		needs_compiler ||= p.decl.distribution == "build"
	}
	if needs_compiler {
		tc = find_toolchain()
	}
	libraries := build_libraries(root, tc, nodes, source_dirs, &state, opts.offline, "nothing was installed")
	staged_libraries := make([]string, len(libraries))
	for l, i in libraries {
		if l.installed {
			continue
		}
		staged_libraries[i] = join(staging, "libraries", l.dependency, l.target)
		make_dirs(staged_libraries[i])
		if err := os.copy_file(join(staged_libraries[i], l.file), l.path); err != nil {
			die("cannot stage %s: %s", l.path, os.error_string(err))
		}
	}
	for &p in tools {
		prepare_tool(root, staging, tc, &p, &state, opts)
	}

	// Every fetch and build succeeded. Publish the staged results.
	forget_replaced(root, state, nodes, staged, libraries, staged_libraries, tools[:])
	new_state := State{}
	for n, i in nodes {
		dest := join(root, "deps", n.name)
		if staged[i] != "" {
			replace_dir(dest, staged[i], staging)
		}
		append_elem(&new_state.dependencies, Installed_Dependency{n.name, n.source.commit, dest})
	}
	for l, i in libraries {
		if staged_libraries[i] != "" {
			replace_dir(join(root, "deps", library_dir(l.dependency, l.target)), staged_libraries[i], staging)
		}
		append_elem(&new_state.libraries, Installed_Library{l.dependency, l.target, l.key})
	}
	for e in graph.imports {
		append_elem(&new_state.bindings, Installed_Binding{
			name = e.name,
			commit = find_node(nodes, e.dependency).source.commit,
			package_dir = join(root, "deps", e.dependency, e.package_path),
		})
	}
	for &p in tools {
		dest := join(root, "deps", ".tools", p.decl.name)
		if p.staged_source != "" {
			replace_dir(join(dest, "source"), p.staged_source, staging)
		} else if p.decl.distribution == "asset" {
			discard_dir(join(dest, "source"), staging)
		}
		if p.staged_bin != "" {
			replace_dir(join(dest, "bin"), p.staged_bin, staging)
		}
		append_elem(&new_state.tools, Installed_Tool{
			name = p.decl.name,
			commit = p.source.commit,
			artifact_key = p.artifact_key,
			executable = join(dest, "bin", p.executable),
		})
	}
	// Remove installations that the graph no longer contains.
	for old in state.dependencies {
		if find_node(nodes, old.name) == nil {
			info("removing %s", old.name)
			discard_dir(join(root, "deps", old.name), staging)
		}
	}
	remove_old_libraries: for old in state.libraries {
		for l in libraries {
			if l.dependency == old.dependency && l.target == old.target {
				continue remove_old_libraries
			}
		}
		dir := join(root, "deps", library_dir(old.dependency, old.target))
		discard_dir(dir, staging)
		// These fail while the directories still hold other libraries.
		os.remove(os.dir(dir))
		os.remove(os.dir(os.dir(dir)))
	}
	for old in state.tools {
		if find_tool(&m, old.name) == nil {
			info("removing tool %s", old.name)
			discard_dir(join(root, "deps", ".tools", old.name), staging)
		}
	}

	new_lock := Lockfile {
		version       = LOCK_VERSION,
		manifest_hash = hash,
		overrides     = overrides,
		imports       = graph.imports,
		dependencies  = nodes,
	}
	for p in tools {
		append_elem(&new_lock.tools, p.locked)
	}
	write_lockfile(root, new_lock)
	write_state(root, new_state)
	remove_tree(tmp_root)
	info("installed %d %s and %d %s", len(nodes), len(nodes) == 1 ? "dependency" : "dependencies", len(tools), len(tools) == 1 ? "tool" : "tools")
}

@(private = "file")
append_elem :: proc(s: ^[]$T, v: T) {
	d := make([dynamic]T, len(s^), len(s^) + 1)
	copy(d[:], s^)
	append(&d, v)
	s^ = d[:]
}

/*
Records the installation without the entries that are about to change.
Publication replaces several directories, then the lockfile, then the state. If
mead stops in between, the next install finds no record of those entries and
installs them again from the lockfile that is in place, instead of trusting
directories that may belong to another commit.
*/
@(private = "file")
forget_replaced :: proc(root: string, state: State, nodes: []Locked_Dependency, staged: []string, libraries: []Built_Library, staged_libraries: []string, tools: []Planned_Tool) {
	replaced: map[string]bool
	for n, i in nodes {
		if staged[i] != "" {
			replaced[n.name] = true
		}
	}
	for l, i in libraries {
		if staged_libraries[i] != "" {
			replaced[library_dir(l.dependency, l.target)] = true
		}
	}
	for p in tools {
		if p.staged_source != "" || p.staged_bin != "" {
			replaced[join(".tools", p.decl.name)] = true
		}
	}
	if len(replaced) == 0 {
		return
	}
	kept := State{}
	for d in state.dependencies {
		if !replaced[d.name] {
			append_elem(&kept.dependencies, d)
		}
	}
	for l in state.libraries {
		if !replaced[library_dir(l.dependency, l.target)] {
			append_elem(&kept.libraries, l)
		}
	}
	for t in state.tools {
		if !replaced[join(".tools", t.name)] {
			moved := t
			// Stay correct when the project directory has moved since the installation.
			moved.executable = join(root, relative_path(state.project_root, t.executable))
			append_elem(&kept.tools, moved)
		}
	}
	write_state(root, kept)
}

// Moves a directory into the staging area, so that it disappears in one step.
// Returns its new place, or "" if there was nothing to move.
@(private = "file")
move_aside :: proc(dir: string, staging: string) -> string {
	if !os.exists(dir) && !is_symlink(dir) {
		return ""
	}
	old := join(staging, strings.concatenate({"old-", os.base(dir), "-", unique_suffix()}))
	if err := os.rename(dir, old); err != nil {
		die("cannot move %s aside: %s", dir, os.error_string(err))
	}
	return old
}

// Removes an installed directory without ever leaving a part of it in place.
@(private = "file")
discard_dir :: proc(dir: string, staging: string) {
	if old := move_aside(dir, staging); old != "" {
		remove_tree(old)
	}
}

// Swaps a staged directory into place. The previous content is removed only
// after the new content is in place.
@(private = "file")
replace_dir :: proc(dest: string, staged: string, staging: string) {
	make_dirs(os.dir(dest))
	old := move_aside(dest, staging)
	if err := os.rename(staged, dest); err != nil {
		if old != "" {
			os.rename(old, dest)
		}
		die("cannot install %s: %s", dest, os.error_string(err))
	}
	if old != "" {
		remove_tree(old)
	}
}

read_author_manifest :: proc(dir: string, label: string) -> (m: Manifest, found: bool, err: string) {
	path := join(dir, MANIFEST_FILE)
	if !os.is_file(path) {
		return m, false, ""
	}
	source, _ := read_file(path)
	m, err = parse_manifest(source, fmt.aprintf("%s/%s", label, MANIFEST_FILE))
	return m, true, err
}

// An updated name refreshes its repository everywhere in the graph, so all
// importers move together.
@(private = "file")
origins_to_refresh :: proc(opts: Install_Options, m: ^Manifest, overrides: []Locked_Override, lock: ^Lockfile) -> map[string]bool {
	keys: map[string]bool
	for name in opts.update {
		if d := find_dependency(m, name); d != nil {
			git, _, _ := apply_override(overrides, d.git, {})
			keys[origin_key(git)] = true
		}
		dependency := name
		if e := find_import(lock.imports, name); e != nil {
			dependency = e.dependency
		}
		if n := find_node(lock.dependencies, dependency); n != nil {
			keys[origin_key(n.source.git)] = true
		}
	}
	return keys
}

// Exports a dependency into the staging directory, or returns "" if it is already installed.
@(private = "file")
stage_dependency :: proc(root, staging: string, n: Locked_Dependency, state: ^State, offline: bool) -> string {
	dir, up_to_date := installed_dir(root, state, n)
	staged := ""
	if !up_to_date {
		staged = join(staging, "deps", n.name)
		export_source(n.name, n.source, staged, offline)
		dir = staged
	}
	if staged != "" && os.is_file(join(dir, ".gitmodules")) {
		warn("%s uses Git submodules, which mead does not fetch", n.name)
	}
	return staged
}

// Checks that every bare name in a graph points at a package inside its checkout.
check_packages :: proc(source_dirs: map[string]string, imports: []Locked_Import, nodes: []Locked_Dependency) {
	check :: proc(source_dirs: map[string]string, imports: []Locked_Import, nodes: []Locked_Dependency) {
		for e in imports {
			dir := source_dirs[e.dependency]
			checkout_real, _ := real_path(dir)
			package_real, exists := real_path(join(dir, e.package_path))
			if !exists || !os.is_directory(package_real) {
				die("dependency %q has no package directory %q at %s", e.name, e.package_path, short_commit(find_node(nodes, e.dependency).source.commit))
			}
			if !path_within(checkout_real, package_real) {
				die("dependency %q: package path %q resolves outside the repository", e.name, e.package_path)
			}
			if len(walk_files_shallow(package_real, ".odin")) == 0 {
				warn("dependency %q: %s contains no .odin files", e.name, e.package_path)
			}
		}
	}
	check(source_dirs, imports, nodes)
	for n in nodes {
		check(source_dirs, n.imports, nodes)
	}
}

walk_files_shallow :: proc(dir: string, ext: string) -> [dynamic]string {
	out: [dynamic]string
	infos, err := os.read_all_directory_by_path(dir, context.allocator)
	if err != nil {
		return out
	}
	for fi in infos {
		if strings.has_suffix(fi.name, ext) {
			append(&out, fi.name)
		}
	}
	return out
}

// Finds the author's executable target that a tool names.
tool_target :: proc(name, target_name: string, author: ^Manifest, has_author: bool) -> ^Target {
	if !has_author {
		die("tool %q: the repository has no %s; tools need an author manifest with an executable target", name, MANIFEST_FILE)
	}
	target := find_target(author, target_name)
	if target == nil {
		die("tool %q: the author's manifest has no target named %q", name, target_name)
	}
	if target.kind != .Executable {
		die("tool %q: target %q is a %s, not an executable", name, target.name, TARGET_KIND_NAMES[target.kind])
	}
	return target
}

@(private = "file")
prepare_tool :: proc(root, staging: string, tc: Toolchain, p: ^Planned_Tool, state: ^State, opts: Install_Options) {
	if p.decl.distribution == "asset" {
		prepare_asset_tool(root, staging, p, state, opts)
		return
	}
	name := p.decl.name
	dest := join(root, "deps", ".tools", name)
	installed := find_installed_tool(state, name)
	source_dir := join(dest, "source")
	source_current := installed != nil && installed.commit == p.source.commit && os.is_directory(source_dir)
	if !source_current {
		repo, err := ensure_commit(p.source, opts.offline)
		if err != "" {
			die("tool %s: %s", name, err)
		}
		p.source.object_format = repo_object_format(repo)
		p.staged_source = join(staging, "tools", name, "source")
		if eerr := export_commit(repo, p.source.commit, p.staged_source); eerr != "" {
			die("tool %s: %s", name, eerr)
		}
		source_dir = p.staged_source
	}
	if p.source.object_format == "" {
		p.source.object_format = object_format_for(p.source.commit)
	}

	author, has_author, aerr := read_author_manifest(source_dir, fmt.aprintf("deps/.tools/%s/source", name))
	if aerr != "" {
		die("tool %q: %s", name, aerr)
	}
	target := tool_target(name, p.decl.target, &author, has_author)
	package_real, exists := real_path(join(source_dir, target.path))
	source_real, _ := real_path(source_dir)
	if !exists || !path_within(source_real, package_real) {
		die("tool %q: target path %q is missing or leaves the repository", name, target.path)
	}

	locked_target := lock_target(target^)
	if p.previous != nil && !p.resolved && p.previous.source.commit == p.source.commit {
		prev := p.previous.target
		if prev.path != locked_target.path || strings.join(prev.flags, "\x00") != strings.join(locked_target.flags, "\x00") {
			die("tool %q: the author's target at the locked commit differs from mead.lock", name)
		}
	}
	// A tool is compiled on its own, so its graph is separate from the project's
	// and follows the overrides of the tool's author.
	input := Graph_Input {
		owner        = fmt.aprintf("tool %q", name),
		root_key     = origin_key(p.source.git),
		dependencies = author.dependencies[:],
		overrides    = overrides_to_locked(author),
		refresh_all  = p.resolved,
		locked       = opts.locked,
		offline      = opts.offline,
	}
	if p.previous != nil && !p.resolved {
		// The tool's commit is unchanged, and so are its author's overrides.
		input.prev_imports = p.previous.imports
		input.prev_nodes = p.previous.dependencies
		input.prev_overrides = input.overrides
		input.prev_has_graph = true
	} else if p.previous != nil {
		input.prev_nodes = p.previous.dependencies
	}
	p.graph = resolve_graph(input)
	p.locked = Locked_Tool{
		name = name,
		source = p.source,
		distribution = p.decl.distribution,
		target = locked_target,
		imports = p.graph.imports,
		dependencies = graph_nodes(p.graph),
	}

	p.executable = output_name(name, .Executable)
	unchanged := "the previously installed tool is unchanged"
	unit := Compile_Unit {
		label      = strings.concatenate({"tool ", name}),
		work_name  = strings.concatenate({"tool-", name}),
		source     = p.source,
		source_dir = source_dir,
		target     = locked_target,
		imports    = p.locked.imports,
		nodes      = p.locked.dependencies,
		libraries  = build_libraries(root, tc, p.locked.dependencies, nil, nil, opts.offline, unchanged),
		offline    = opts.offline,
		on_failure = unchanged,
	}
	p.artifact_key = artifact_key(tc, unit)
	if installed != nil && installed.artifact_key == p.artifact_key && source_current && os.is_file(join(dest, "bin", p.executable)) {
		return
	}
	artifact := build_artifact(root, tc, unit, p.artifact_key)
	p.staged_bin = join(staging, "tools", name, "bin")
	make_dirs(p.staged_bin)
	built := join(artifact, "bin", output_name(target.name, .Executable))
	if err := os.copy_file(join(p.staged_bin, p.executable), built); err != nil {
		die("tool %q: cannot stage %s: %s", name, built, os.error_string(err))
	}
	// Keep any runtime files that the build placed beside the executable.
	for f in walk_files_shallow(join(artifact, "bin"), "") {
		if f != output_name(target.name, .Executable) {
			os.copy_file(join(p.staged_bin, f), join(artifact, "bin", f))
		}
	}
}
