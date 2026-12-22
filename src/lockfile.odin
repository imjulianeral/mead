package mead

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

LOCK_FILE :: "mead.lock"
LOCK_VERSION :: 2
// Version 1 predates dependency graphs. Mead still reuses its commits.
LOCK_VERSION_1 :: 1
STATE_FILE :: "state.json"

Locked_Selector :: struct {
	kind:           string `json:"kind"`,
	value:          string `json:"value"`,
	// Only version selectors have these.
	version_source: string `json:"version_source,omitempty"`,
	// Nil instead of false, because omitempty always writes booleans.
	prereleases:    Maybe(bool) `json:"prereleases,omitempty"`,
}

// How messages show a selection, such as `tag=v1.0.0` or `version ">=1.0.0"`.
selector_label :: proc(s: Locked_Selector) -> string {
	if s.kind == "version" {
		return fmt.aprintf("version %q", s.value)
	}
	return fmt.aprintf("%s=%s", s.kind, s.value)
}

// The exact identity of one Git source.
Locked_Source :: struct {
	git:           string          `json:"git"`,
	selector:      Locked_Selector `json:"selector"`,
	// Fully qualified ref, such as refs/tags/v1.2.3. Empty for a `rev` selector.
	ref:           string          `json:"ref"`,
	object_format: string          `json:"object_format"`,
	commit:        string          `json:"commit"`,
	// The GitHub release ID for a `release` selector, otherwise 0.
	release_id:    i64             `json:"release_id"`,
}

// One bare name that a manifest binds to a dependency.
Locked_Import :: struct {
	name:           string          `json:"name"`,
	// The declaration as written, before overrides.
	git:            string          `json:"git"`,
	selector:       Locked_Selector `json:"selector"`,
	requested_path: string          `json:"requested_path"`,
	// The author's library target that the name links, if any.
	library:        string          `json:"library,omitempty"`,
	// The name of the locked dependency, which is also its directory under deps/.
	dependency:     string          `json:"dependency"`,
	// The package directory inside the checkout that the bare name resolves to.
	package_path:   string          `json:"package_path"`,
}

Locked_Override :: struct {
	origin:   string          `json:"origin"`,
	git:      string          `json:"git"`,
	selector: Locked_Selector `json:"selector"`,
}

// One repository in a dependency graph.
Locked_Dependency :: struct {
	name:            string          `json:"name"`,
	source:          Locked_Source   `json:"source"`,
	// The author's default package directory.
	package_path:    string          `json:"package_path"`,
	author_manifest: bool            `json:"author_manifest"`,
	// The names that the author's manifest declares.
	imports:         []Locked_Import `json:"imports"`,
	// The library targets that some importer links.
	libraries:       []Locked_Library `json:"libraries,omitempty"`,
}

Locked_Library :: struct {
	target: Locked_Target `json:"target"`,
	abi:    Library_Abi   `json:"abi"`,
}

// One prebuilt file of a GitHub release.
Locked_Asset :: struct {
	using contract: Asset `json:"contract"`,
	id:             i64    `json:"id"`,
	// The SHA-256 digest. Empty until mead or GitHub has computed it.
	digest:         string `json:"digest"`,
}

Locked_Target :: struct {
	name:  string   `json:"name"`,
	kind:  string   `json:"kind"`,
	path:  string   `json:"path"`,
	flags: []string `json:"flags"`,
}

Locked_Tool :: struct {
	name:         string        `json:"name"`,
	source:       Locked_Source `json:"source"`,
	distribution: string        `json:"distribution"`,
	// The author's target definition at the locked commit.
	target:       Locked_Target `json:"target"`,
	// Every release asset that the author declares, for `asset` distributions.
	assets:       []Locked_Asset      `json:"assets,omitempty"`,
	// The tool's own dependency graph.
	imports:      []Locked_Import     `json:"imports"`,
	dependencies: []Locked_Dependency `json:"dependencies"`,
}

Lockfile :: struct {
	version:       int                 `json:"version"`,
	manifest_hash: string              `json:"manifest_hash"`,
	overrides:     []Locked_Override   `json:"overrides"`,
	// The project's own bare names.
	imports:       []Locked_Import     `json:"imports"`,
	dependencies:  []Locked_Dependency `json:"dependencies"`,
	tools:         []Locked_Tool       `json:"tools"`,
}

@(private = "file")
Lockfile_V1 :: struct {
	manifest_hash: string        `json:"manifest_hash"`,
	dependencies:  []struct {
		name:           string        `json:"name"`,
		source:         Locked_Source `json:"source"`,
		requested_path: string        `json:"requested_path"`,
		package_path:   string        `json:"package_path"`,
	} `json:"dependencies"`,
	tools:         []Locked_Tool `json:"tools"`,
}

// Machine-specific installation state. It lives under .mead/ and is never committed.
Installed_Dependency :: struct {
	name:        string `json:"name"`,
	commit:      string `json:"commit"`,
	install_dir: string `json:"install_dir"`,
}

// Where one of the project's bare names points.
Installed_Binding :: struct {
	name:        string `json:"name"`,
	commit:      string `json:"commit"`,
	package_dir: string `json:"package_dir"`,
}

Installed_Library :: struct {
	dependency:   string `json:"dependency"`,
	target:       string `json:"target"`,
	artifact_key: string `json:"artifact_key"`,
}

Installed_Tool :: struct {
	name:         string `json:"name"`,
	commit:       string `json:"commit"`,
	artifact_key: string `json:"artifact_key"`,
	executable:   string `json:"executable"`,
}

State :: struct {
	version:      int                    `json:"version"`,
	project_root: string                 `json:"project_root"`,
	bindings:     []Installed_Binding    `json:"bindings"`,
	dependencies: []Installed_Dependency `json:"dependencies"`,
	libraries:    []Installed_Library    `json:"libraries"`,
	tools:        []Installed_Tool       `json:"tools"`,
}

selector_to_locked :: proc(s: Selector) -> Locked_Selector {
	return {SELECTOR_NAMES[s.kind], s.value, s.version_source, s.prereleases ? true : nil}
}

selector_from_locked :: proc(l: Locked_Selector) -> Selector {
	for name, kind in SELECTOR_NAMES {
		if name == l.kind {
			return {kind, l.value, l.version_source, l.prereleases.? or_else false}
		}
	}
	return {}
}

selector_matches :: proc(s: Selector, l: Locked_Selector) -> bool {
	return selector_to_locked(s) == l
}

load_lockfile :: proc(root: string) -> (lock: Lockfile, found: bool) {
	path := join(root, LOCK_FILE)
	data, ok := read_file(path)
	if !ok {
		return {}, false
	}
	header: struct {
		version: int `json:"version"`,
	}
	if err := json.unmarshal_string(data, &header); err != nil {
		die("%s is not a valid mead lockfile: %v", path, err)
	}
	switch header.version {
	case LOCK_VERSION:
		if err := json.unmarshal_string(data, &lock); err != nil {
			die("%s is not a valid mead lockfile: %v", path, err)
		}
	case LOCK_VERSION_1:
		v1: Lockfile_V1
		if err := json.unmarshal_string(data, &v1); err != nil {
			die("%s is not a valid mead lockfile: %v", path, err)
		}
		lock = {version = LOCK_VERSION_1, manifest_hash = v1.manifest_hash, tools = v1.tools}
		lock.imports = make([]Locked_Import, len(v1.dependencies))
		lock.dependencies = make([]Locked_Dependency, len(v1.dependencies))
		for d, i in v1.dependencies {
			lock.imports[i] = {name = d.name, git = d.source.git, selector = d.source.selector, requested_path = d.requested_path, dependency = d.name, package_path = d.package_path}
			lock.dependencies[i] = {name = d.name, source = d.source, package_path = d.package_path}
		}
	case:
		die("%s has unsupported lockfile version %d (this mead writes version %d)", path, header.version, LOCK_VERSION)
	}
	// Locked values reach git as arguments and become paths, so they must have their exact shapes.
	for o in lock.overrides {
		validate_locked_request(path, o.origin, o.git, o.selector)
	}
	validate_locked_graph(path, lock.imports, lock.dependencies)
	for t in lock.tools {
		validate_locked_source(path, t.name, t.source)
		validate_locked_graph(path, t.imports, t.dependencies)
		for a in t.assets {
			if a.digest != "" && (len(a.digest) != 64 || !is_hex(a.digest)) {
				die("%s: asset %q has an invalid digest %q", path, a.name, a.digest)
			}
			if clean, verr := validate_rel_path(a.entry); a.entry != "" && (verr != "" || clean != a.entry) {
				die("%s: asset %q has an invalid entry %q", path, a.name, a.entry)
			}
		}
	}
	return lock, true
}

@(private = "file")
validate_locked_graph :: proc(path: string, imports: []Locked_Import, nodes: []Locked_Dependency) {
	check_name :: proc(path, name: string) {
		if verr := validate_dependency_name(name); verr != "" {
			die("%s: invalid dependency name %q: %s", path, name, verr)
		}
	}
	check_path :: proc(path, name, value: string) {
		if clean, verr := validate_rel_path(value); verr != "" || clean != value {
			die("%s: %q has an invalid package path %q", path, name, value)
		}
	}
	check_imports :: proc(path: string, imports: []Locked_Import, nodes: []Locked_Dependency) {
		for e in imports {
			check_name(path, e.name)
			validate_locked_request(path, e.name, e.git, e.selector)
			check_path(path, e.name, e.package_path)
			if e.requested_path != "" {
				check_path(path, e.name, e.requested_path)
			}
			if find_node(nodes, e.dependency) == nil {
				die("%s: %q refers to the missing dependency %q", path, e.name, e.dependency)
			}
		}
	}
	check_imports(path, imports, nodes)
	for n in nodes {
		check_name(path, n.name)
		validate_locked_source(path, n.name, n.source)
		check_path(path, n.name, n.package_path)
		check_imports(path, n.imports, nodes)
		for l in n.libraries {
			check_name(path, l.target.name)
			check_path(path, l.target.name, l.target.path)
			check_path(path, l.target.name, l.abi.bindings)
			for e in l.abi.exports {
				if !is_c_symbol(e) {
					die("%s: %q has an invalid exported symbol %q", path, l.target.name, e)
				}
			}
			for f in l.target.flags {
				if verr := validate_flag(f); verr != "" {
					die("%s: %q has an invalid flag %q: %s", path, l.target.name, f, verr)
				}
			}
		}
	}
}

@(private = "file")
validate_locked_request :: proc(path, name, git: string, sel: Locked_Selector) {
	if verr := validate_git_url(git); verr != "" {
		die("%s: %q has an invalid origin: %s", path, name, verr)
	}
	s := selector_from_locked(sel)
	valid := s.kind != .None
	if s.kind == .Version {
		_, verr := parse_version_range(s.value)
		valid = verr == "" && (s.version_source == "tags" || s.version_source == "releases")
	} else {
		valid = valid && validate_ref_name(sel.value) == ""
	}
	if !valid {
		die("%s: %q has an invalid selector %s=%q", path, name, sel.kind, sel.value)
	}
}

@(private = "file")
validate_locked_source :: proc(path, name: string, src: Locked_Source) {
	if !is_hex(src.commit) || (len(src.commit) != 40 && len(src.commit) != 64) {
		die("%s: %q has an invalid commit ID %q", path, name, src.commit)
	}
	if src.ref != "" && (!strings.has_prefix(src.ref, "refs/") || validate_ref_name(src.ref) != "") {
		die("%s: %q has an invalid ref %q", path, name, src.ref)
	}
	if verr := validate_git_url(src.git); verr != "" {
		die("%s: %q has an invalid origin: %s", path, name, verr)
	}
}

write_lockfile :: proc(root: string, lock: Lockfile) {
	path := join(root, LOCK_FILE)
	text := to_json(lock)
	if old, ok := read_file(path); ok && old == text {
		return
	}
	write_file_atomic(path, text)
}

state_path :: proc(root: string) -> string {
	return join(root, ".mead", STATE_FILE)
}

load_state :: proc(root: string) -> State {
	data, ok := read_file(state_path(root))
	state: State
	if !ok {
		return state
	}
	if err := json.unmarshal_string(data, &state); err != nil {
		warn("ignoring unreadable %s", state_path(root))
		return {}
	}
	if problem := state_problem(state); problem != "" {
		warn("ignoring invalid %s: %s", state_path(root), problem)
		return {}
	}
	return state
}

// Mead never commits its state, but a repository can still contain one. Its
// names and paths decide what mead deletes and runs, so they need their exact shapes.
state_problem :: proc(state: State) -> string {
	check_name :: proc(name: string) -> string {
		if verr := validate_dependency_name(name); verr != "" {
			return fmt.aprintf("invalid name %q: %s", name, verr)
		}
		return ""
	}
	for d in state.dependencies {
		if problem := check_name(d.name); problem != "" {
			return problem
		}
	}
	for l in state.libraries {
		for name in ([]string{l.dependency, l.target}) {
			if problem := check_name(name); problem != "" {
				return problem
			}
		}
	}
	for t in state.tools {
		if problem := check_name(t.name); problem != "" {
			return problem
		}
		bin := join(state.project_root, "deps", ".tools", t.name, "bin")
		if !os.is_absolute_path(t.executable) || !path_within(bin, absolute(t.executable)) {
			return fmt.aprintf("the executable of tool %q is outside its directory", t.name)
		}
	}
	return ""
}

/*
Takes the project lock. Mead deletes and replaces files below .mead/ and deps/.
A repository can contain symlinks at those paths, and following one would
change files elsewhere, so mead refuses them before it touches anything.
*/
lock_project :: proc(root: string) -> File_Lock {
	refuse_link :: proc(path: string) {
		if is_symlink(path) {
			die("%s is a symbolic link; mead deletes and replaces files there, so it must not be a link", path)
		}
	}
	for path in ([]string{".mead", ".mead/bin", ".mead/build", ".mead/editor", ".mead/tmp", ".mead/project.lock", "deps", "deps/.libs", "deps/.tools"}) {
		refuse_link(join(root, path))
	}
	// Mead writes through these directories' entries as well.
	for parent in ([]string{".mead/bin", "deps/.libs", "deps/.tools"}) {
		infos, _ := os.read_all_directory_by_path(join(root, parent), context.allocator)
		for fi in infos {
			refuse_link(join(root, parent, fi.name))
		}
	}
	return lock_acquire(join(root, ".mead", "project.lock"))
}

write_state :: proc(root: string, state: State) {
	s := state
	s.version = 1
	s.project_root = root
	write_file_atomic(state_path(root), to_json(s))
}

to_json :: proc(v: any) -> string {
	opts := json.Marshal_Options{pretty = true, use_spaces = true, spaces = 2}
	data, err := json.marshal(v, opts)
	if err != nil {
		die("cannot encode JSON: %v", err)
	}
	return strings.concatenate({collapse_empty_arrays(string(data)), "\n"})
}

// The pretty printer spreads empty arrays over several lines.
@(private = "file")
collapse_empty_arrays :: proc(s: string) -> string {
	b := strings.builder_make()
	in_string := false
	i := 0
	for i < len(s) {
		if in_string {
			if s[i] == '\\' && i + 1 < len(s) {
				strings.write_string(&b, s[i:i + 2])
				i += 2
				continue
			}
			in_string = s[i] != '"'
		} else if s[i] == '"' {
			in_string = true
		} else if s[i] == '[' {
			j := i + 1
			for j < len(s) && (s[j] == ' ' || s[j] == '\n' || s[j] == '\t' || s[j] == '\r') {
				j += 1
			}
			if j < len(s) && s[j] == ']' {
				strings.write_string(&b, "[]")
				i = j + 1
				continue
			}
		}
		strings.write_byte(&b, s[i])
		i += 1
	}
	return strings.to_string(b)
}

find_locked_tool :: proc(lock: ^Lockfile, name: string) -> ^Locked_Tool {
	for &t in lock.tools {
		if t.name == name {
			return &t
		}
	}
	return nil
}

find_installed_dependency :: proc(state: ^State, name: string) -> ^Installed_Dependency {
	for &d in state.dependencies {
		if d.name == name {
			return &d
		}
	}
	return nil
}

find_installed_binding :: proc(state: ^State, name: string) -> ^Installed_Binding {
	for &b in state.bindings {
		if b.name == name {
			return &b
		}
	}
	return nil
}

// The installed sources of a locked dependency, if they are at its commit.
installed_dir :: proc(root: string, state: ^State, d: Locked_Dependency) -> (dir: string, ok: bool) {
	if state == nil {
		return "", false
	}
	inst := find_installed_dependency(state, d.name)
	dir = join(root, "deps", d.name)
	return dir, inst != nil && inst.commit == d.source.commit && os.is_directory(dir)
}

find_installed_tool :: proc(state: ^State, name: string) -> ^Installed_Tool {
	for &t in state.tools {
		if t.name == name {
			return &t
		}
	}
	return nil
}

// Ensures the ignore rules that keep installed and generated files out of commits.
ensure_gitignore :: proc(root: string) {
	path := join(root, ".gitignore")
	existing, _ := read_file(path)
	lines := strings.split_lines(existing)
	has :: proc(lines: []string, entry: string) -> bool {
		for l in lines {
			if strings.trim_space(l) == entry {
				return true
			}
		}
		return false
	}
	b := strings.builder_make()
	strings.write_string(&b, existing)
	if len(existing) > 0 && !strings.has_suffix(existing, "\n") {
		strings.write_byte(&b, '\n')
	}
	changed := false
	for entry in ([]string{"/deps/", "/.mead/"}) {
		if !has(lines, entry) {
			strings.write_string(&b, entry)
			strings.write_byte(&b, '\n')
			changed = true
		}
	}
	if changed {
		if err := os.write_entire_file(path, strings.to_string(b)); err != nil {
			warn("cannot update %s: %s", path, os.error_string(err))
		}
	}
}
