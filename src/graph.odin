package mead

import "core:fmt"
import "core:strings"

/*
Dependency graphs. A graph starts at one manifest (the project's or a tool's)
and follows the author manifest of every dependency at its selected commit.
A repository origin appears once in a graph, at one commit, so every importer
of a package shares one package directory and one set of Odin types.
*/

Graph_Input :: struct {
	// The manifest that starts the graph, for messages: `the project` or `tool "x"`.
	owner:            string,
	is_project:       bool,
	// The origin of the starting manifest, when it is known. Returning to it is a cycle.
	root_key:         string,
	dependencies:     []Dependency,
	overrides:        []Locked_Override,
	// The locked graph whose commits are reused.
	prev_imports:     []Locked_Import,
	prev_nodes:       []Locked_Dependency,
	prev_overrides:   []Locked_Override,
	// False when the lockfile predates graphs and does not record author manifests fully.
	prev_has_graph:   bool,
	// Origins whose selections are resolved again.
	refresh:          map[string]bool,
	refresh_all:      bool,
	locked:           bool,
	offline:          bool,
	// Installed sources can supply author manifests without the shared cache.
	install_root:     string,
	state:            ^State,
}

Graph_Node :: struct {
	key:            string,
	parent:         int,
	// The first route from the starting manifest to this node.
	route:          string,
	manifest_error: string,
	// The nodes that locked.imports refer to.
	targets:        []int,
	locked:         Locked_Dependency,
}

Graph :: struct {
	imports: []Locked_Import,
	nodes:   [dynamic]Graph_Node,
}

// One declaration in the graph, after overrides.
@(private = "file")
Request :: struct {
	name:       string,
	route:      string,
	at_root:    bool,
	key:        string,
	git:        string,
	selector:   Locked_Selector,
	overridden: bool,
	declared:   Dependency,
}

@(private = "file")
Selection :: struct {
	source:   Locked_Source,
	// Whether the origin was asked, rather than the lockfile.
	resolved: bool,
}

// What an author's manifest says at one commit.
@(private = "file")
Author_Info :: struct {
	requests:       []Dependency,
	has_manifest:   bool,
	package_path:   string,
	manifest_error: string,
	contracts:      []Locked_Library,
	// Whether contracts lists every library target, or only those the lockfile kept.
	complete:       bool,
}

@(private = "file")
Resolver :: struct {
	using input:    Graph_Input,
	graph:          Graph,
	root_targets:   []int,
	requests:       [dynamic]Request,
	// The selection of each origin in the current pass.
	choices:        map[string]Selection,
	selections:     map[string]Selection,
	authors:        map[string]Author_Info,
	used_overrides: map[string]bool,
}

// Identifies a repository regardless of how its URL is spelled, so that HTTPS
// and SSH origins of one repository count as the same dependency.
origin_key :: proc(url: string) -> string {
	if strings.has_prefix(url, "file://") {
		return strings.trim_right(url, "/")
	}
	rest := url
	if i := strings.index(url, "://"); i >= 0 {
		rest = url[i + 3:]
	} else if colon := strings.index_byte(url, ':'); colon >= 0 {
		// scp-like syntax: user@host:path
		rest = strings.concatenate({url[:colon], "/", strings.trim_left(url[colon + 1:], "/")})
	}
	host, path := rest, ""
	if i := strings.index_byte(rest, '/'); i >= 0 {
		host, path = rest[:i], rest[i + 1:]
	}
	if i := strings.last_index_byte(host, '@'); i >= 0 {
		host = host[i + 1:]
	}
	host = strings.to_lower(host)
	path = strings.trim_suffix(strings.trim_right(path, "/"), ".git")
	if host == "github.com" {
		path = strings.to_lower(path)
	}
	return strings.concatenate({host, "/", path})
}

overrides_to_locked :: proc(m: Manifest) -> []Locked_Override {
	out := make([]Locked_Override, len(m.overrides))
	for o, i in m.overrides {
		out[i] = {o.origin, o.git, selector_to_locked(o.selector)}
	}
	return out
}

// Overrides apply once: the replacement is not looked up again.
apply_override :: proc(overrides: []Locked_Override, git: string, sel: Locked_Selector) -> (string, Locked_Selector, bool) {
	key := origin_key(git)
	for o in overrides {
		if origin_key(o.origin) == key {
			return o.git, o.selector, true
		}
	}
	return git, sel, false
}

find_import :: proc(imports: []Locked_Import, name: string) -> ^Locked_Import {
	for &e in imports {
		if e.name == name {
			return &e
		}
	}
	return nil
}

find_node :: proc(nodes: []Locked_Dependency, name: string) -> ^Locked_Dependency {
	for &n in nodes {
		if n.name == name {
			return &n
		}
	}
	return nil
}

graph_nodes :: proc(g: Graph) -> []Locked_Dependency {
	out := make([]Locked_Dependency, len(g.nodes))
	for n, i in g.nodes {
		out[i] = n.locked
	}
	return out
}

/*
Selecting a revision decides which author manifest applies, and that manifest
can add constraints on other origins. So mead walks the graph with its current
choices, chooses again from every constraint it met, and repeats until nothing
changes. It always takes the newest version that satisfies the constraints and
never tries an older version of one dependency to avoid a conflict in another.
*/
resolve_graph :: proc(input: Graph_Input) -> Graph {
	MAX_PASSES :: 100
	r := Resolver{input = input}
	for pass := 0; ; pass += 1 {
		if pass == MAX_PASSES {
			die("the version ranges in the graph of %s do not settle on one selection; pin a dependency with an exact `tag` or `rev`", r.owner)
		}
		walk_graph(&r)
		changed, conflict := choose_again(&r)
		if changed {
			continue
		}
		if conflict != "" {
			check_cycles(&r)
			die("%s", conflict)
		}
		break
	}
	check_cycles(&r)
	check_node_names(&r)
	report_choices(&r)
	bind_packages(&r, r.owner, r.graph.imports, r.root_targets)
	for n in r.graph.nodes {
		bind_packages(&r, n.route, n.locked.imports, n.targets)
	}
	if r.is_project {
		for o in r.overrides {
			if !r.used_overrides[origin_key(o.origin)] {
				warn("the override for %s matches no dependency", o.origin)
			}
		}
	}
	return r.graph
}

// Builds the graph that the current choices lead to.
@(private = "file")
walk_graph :: proc(r: ^Resolver) {
	r.graph = {}
	r.requests = {}
	clear(&r.used_overrides)
	r.graph.imports, r.root_targets = add_requests(r, -1, r.dependencies)
	// Breadth first, so the names nearest the starting manifest become directory names.
	for i := 0; i < len(r.graph.nodes); i += 1 {
		info := author_info(r, i, false)
		imports, targets := add_requests(r, i, info.requests)
		n := &r.graph.nodes[i]
		n.locked.author_manifest = info.has_manifest
		n.locked.package_path = info.package_path
		n.manifest_error = info.manifest_error
		n.locked.imports, n.targets = imports, targets
	}
}

@(private = "file")
add_requests :: proc(r: ^Resolver, parent: int, declared: []Dependency) -> ([]Locked_Import, []int) {
	imports := make([]Locked_Import, len(declared))
	targets := make([]int, len(declared))
	for d, i in declared {
		imports[i], targets[i] = add_request(r, parent, d)
	}
	return imports, targets
}

@(private = "file")
add_request :: proc(r: ^Resolver, parent: int, d: Dependency) -> (edge: Locked_Import, target: int) {
	base := parent < 0 ? r.owner : r.graph.nodes[parent].route
	q := Request{name = d.name, route = strings.concatenate({base, " -> ", d.name}), at_root = parent < 0, declared = d}
	q.git, q.selector, q.overridden = apply_override(r.overrides, d.git, selector_to_locked(d.selector))
	if q.overridden {
		r.used_overrides[origin_key(d.git)] = true
	}
	q.key = origin_key(q.git)
	if q.key == r.root_key {
		die("dependency cycle: %s returns to %s", q.route, r.owner)
	}
	append(&r.requests, q)

	target = -1
	for n, i in r.graph.nodes {
		if n.key == q.key {
			target = i
		}
	}
	if target < 0 {
		choice, chosen := r.choices[q.key]
		if !chosen {
			choice = select_source(r, q)
			r.choices[q.key] = choice
		}
		target = len(r.graph.nodes)
		append(&r.graph.nodes, Graph_Node {
			key = q.key,
			parent = parent,
			route = q.route,
			locked = {name = d.name, source = choice.source, package_path = "."},
		})
	}
	edge = {
		name           = d.name,
		git            = d.git,
		selector       = selector_to_locked(d.selector),
		requested_path = d.path,
		library        = d.library,
		dependency     = r.graph.nodes[target].locked.name,
	}
	return
}

// Chooses every origin again from all requests of the last walk.
@(private = "file")
choose_again :: proc(r: ^Resolver) -> (changed: bool, conflict: string) {
	for n in r.graph.nodes {
		requests: [dynamic]Request
		for q in r.requests {
			if q.key == n.key {
				append(&requests, q)
			}
		}
		choice, problem := choose_source(r, requests[:])
		if problem != "" {
			if conflict == "" {
				conflict = problem
			}
			continue
		}
		if choice.source.commit != n.locked.source.commit {
			r.choices[n.key] = choice
			changed = true
		}
	}
	return
}

// Finds one revision that satisfies every request for an origin.
@(private = "file")
choose_source :: proc(r: ^Resolver, requests: []Request) -> (choice: Selection, conflict: string) {
	// A graph that the lockfile already settled needs no network access.
	settled := true
	for q in requests {
		src, ok := locked_for(r, q)
		if !ok || (choice.source.commit != "" && src.commit != choice.source.commit) {
			settled = false
			break
		}
		if choice.source.commit == "" {
			choice.source = src
		}
	}
	if settled {
		return
	}

	choice = {}
	exact := false
	for q in requests {
		if q.selector.kind == "version" {
			continue
		}
		s := select_source(r, q)
		if !exact {
			choice, exact = s, true
		} else if s.source.commit != choice.source.commit {
			return {}, conflict_message(r, requests)
		}
	}

	matches: [dynamic][]Version_Candidate
	for q in requests {
		if q.selector.kind == "version" {
			require_network(r, q)
			found, err := matching_versions(q.git, selector_from_locked(q.selector))
			if err != "" {
				die("%s: %s", q.route, err)
			}
			append(&matches, found)
		}
	}
	accepted :: proc(matches: [][]Version_Candidate, commit: string) -> bool {
		outer: for list in matches {
			for c in list {
				if c.commit == commit {
					continue outer
				}
			}
			return false
		}
		return true
	}
	if exact {
		if !accepted(matches[:], choice.source.commit) {
			return {}, conflict_message(r, requests)
		}
	} else {
		key := requests[0].key
		found := false
		if !r.refresh_all && !r.refresh[key] {
			for p in r.prev_nodes {
				if origin_key(p.source.git) == key && accepted(matches[:], p.source.commit) {
					choice, found = {p.source, false}, true
				}
			}
		}
		for c, i in matches[0] {
			if found {
				break
			}
			if accepted(matches[:], c.commit) {
				if ambiguous := ambiguous_version(matches[0], i); ambiguous != "" {
					die("%s: %s", requests[0].route, ambiguous)
				}
				choice, found = {candidate_source(requests[0].git, selector_from_locked(requests[0].selector), c), true}, true
			}
		}
		if !found {
			return {}, conflict_message(r, requests)
		}
	}
	return choice, override_violation(requests, choice.source)
}

// An override replaces exact selections, but it must stay inside declared
// version ranges when its commit has a version to compare.
@(private = "file")
override_violation :: proc(requests: []Request, src: Locked_Source) -> string {
	for q in requests {
		if !q.overridden || q.declared.selector.kind != .Version {
			continue
		}
		candidates, err := version_candidates(src.git, "tags")
		if err != "" {
			die("%s: %s", q.route, err)
		}
		range, _ := parse_version_range(q.declared.selector.value)
		versions: [dynamic]string
		satisfied := false
		for c in candidates {
			if c.commit == src.commit {
				append(&versions, c.tag)
				satisfied ||= range_contains(range, c.version, c.prerelease, true)
			}
		}
		if len(versions) > 0 && !satisfied {
			return fmt.aprintf("the override for %s selects %s, but %s needs %s", q.declared.git, versions[0], q.route, selector_label(selector_to_locked(q.declared.selector)))
		}
	}
	return ""
}

@(private = "file")
conflict_message :: proc(r: ^Resolver, requests: []Request) -> string {
	git := requests[0].git
	b := strings.builder_make()
	fmt.sbprintf(&b, "conflicting revisions of %s:\n", git)
	for q in requests {
		note := q.overridden ? " (override)" : ""
		if q.selector.kind == "version" {
			newest := "no match"
			if found, err := matching_versions(q.git, selector_from_locked(q.selector)); err == "" && len(found) > 0 {
				newest = strings.concatenate({"newest match ", found[0].tag})
			}
			fmt.sbprintf(&b, "    %s  %s%s (%s)\n", q.route, selector_label(q.selector), note, newest)
		} else {
			fmt.sbprintf(&b, "    %s  %s%s -> %s\n", q.route, selector_label(q.selector), note, short_commit(select_source(r, q).source.commit))
		}
	}
	if r.is_project {
		fmt.sbprintf(&b, "Select one revision, or choose it for the whole project in %s:\n    overrides {{\n        override %q tag=\"...\"\n    }}", MANIFEST_FILE, git)
	} else {
		fmt.sbprintf(&b, "A tool uses its own dependency graph. Its author must select one revision or add an override to its %s.", MANIFEST_FILE)
	}
	return strings.to_string(b)
}

@(private = "file")
require_network :: proc(r: ^Resolver, q: Request) {
	if r.locked {
		die("%s is not in %s, and --locked forbids resolving it; run `mead install` without --locked", q.route, LOCK_FILE)
	}
	if r.offline {
		die("%s is not locked, and --offline forbids resolving it", q.route)
	}
}

// Reuses the locked commit of the same request, or resolves it at the origin.
@(private = "file")
select_source :: proc(r: ^Resolver, q: Request) -> Selection {
	if src, ok := locked_for(r, q); ok {
		return {src, false}
	}
	memo := fmt.aprintf("%s\x00%v", q.key, q.selector)
	if s, ok := r.selections[memo]; ok {
		return s
	}
	require_network(r, q)
	src, err := resolve_selector(q.git, selector_from_locked(q.selector))
	if err != "" {
		die("%s: %s", q.route, err)
	}
	s := Selection{src, true}
	r.selections[memo] = s
	return s
}

@(private = "file")
locked_for :: proc(r: ^Resolver, q: Request) -> (src: Locked_Source, ok: bool) {
	if r.refresh_all || r.refresh[q.key] {
		return
	}
	match :: proc(r: ^Resolver, q: Request, e: Locked_Import) -> (src: Locked_Source, ok: bool) {
		git, sel, _ := apply_override(r.prev_overrides, e.git, e.selector)
		if sel != q.selector || origin_key(git) != q.key {
			return
		}
		// An override's range check covers only the declarations that were locked with it.
		if q.overridden && e.selector != selector_to_locked(q.declared.selector) {
			return
		}
		n := find_node(r.prev_nodes, e.dependency)
		if n == nil || origin_key(n.source.git) != q.key {
			return
		}
		return n.source, true
	}
	// The project's own entry comes first: older lockfiles can hold two commits for one selection.
	if q.at_root {
		if e := find_import(r.prev_imports, q.name); e != nil {
			if src, ok = match(r, q, e^); ok {
				return
			}
		}
	}
	for e in r.prev_imports {
		if src, ok = match(r, q, e); ok {
			return
		}
	}
	for n in r.prev_nodes {
		for e in n.imports {
			if src, ok = match(r, q, e); ok {
				return
			}
		}
	}
	return
}

@(private = "file")
report_choices :: proc(r: ^Resolver) {
	for n in r.graph.nodes {
		if !r.choices[n.key].resolved {
			continue
		}
		previous: ^Locked_Source
		for &p in r.prev_nodes {
			if origin_key(p.source.git) == n.key {
				previous = &p.source
				break
			}
		}
		report_resolution(r.is_project ? n.locked.name : fmt.aprintf("%s (for %s)", n.locked.name, r.owner), previous, n.locked.source)
	}
}

// One directory name cannot stand for two repositories.
@(private = "file")
check_node_names :: proc(r: ^Resolver) {
	Use :: struct {
		key, route, git: string,
	}
	uses: map[string]Use
	claim :: proc(r: ^Resolver, uses: ^map[string]Use, name: string, use: Use) {
		folded := strings.to_lower(name)
		other, taken := uses[folded]
		if !taken {
			uses[folded] = use
			return
		}
		if other.key == use.key {
			return
		}
		hint := fmt.aprintf("The tool's author must give one of them another name in its %s.", MANIFEST_FILE)
		if r.is_project {
			hint = fmt.aprintf("Declare one of these repositories in %s under another name. If they are forks of one library, use an override to select one.", MANIFEST_FILE)
		}
		die("dependency name %q refers to two repositories:\n    %s  %s\n    %s  %s\n%s", name, other.route, other.git, use.route, use.git, hint)
	}
	// The starting manifest's names stay reserved even when another name provides the directory.
	for q in r.requests {
		if q.at_root {
			claim(r, &uses, q.name, {q.key, q.route, q.git})
		}
	}
	for n in r.graph.nodes {
		claim(r, &uses, n.locked.name, {n.key, n.route, n.locked.source.git})
	}
}

library_contracts :: proc(m: Manifest) -> []Locked_Library {
	out: [dynamic]Locked_Library
	for t in m.targets {
		if t.has_abi {
			append(&out, Locked_Library{lock_target(t), t.abi})
		}
	}
	return out[:]
}

lock_target :: proc(t: Target) -> Locked_Target {
	return {name = t.name, kind = TARGET_KIND_NAMES[t.kind], path = t.path, flags = t.flags[:]}
}

// Reads what a dependency's author declares at the selected commit.
@(private = "file")
author_info :: proc(r: ^Resolver, index: int, complete: bool) -> Author_Info {
	n := &r.graph.nodes[index]
	src := n.locked.source
	memo := strings.concatenate({n.key, "\x00", src.commit})
	if info, ok := r.authors[memo]; ok && (info.complete || !complete) {
		return info
	}
	info := read_author_info(r, n, complete)
	r.authors[memo] = info
	return info
}

@(private = "file")
read_author_info :: proc(r: ^Resolver, n: ^Graph_Node, complete: bool) -> (info: Author_Info) {
	src := n.locked.source
	info.package_path = "."
	// The lockfile already records the author manifest of an unchanged commit.
	if r.prev_has_graph && !complete && !r.refresh_all && !r.refresh[n.key] {
		for p in r.prev_nodes {
			if p.author_manifest && p.source.commit == src.commit && origin_key(p.source.git) == n.key {
				info.has_manifest = true
				info.package_path = p.package_path
				info.contracts = p.libraries
				info.requests = make([]Dependency, len(p.imports))
				for e, i in p.imports {
					info.requests[i] = {e.name, e.git, selector_from_locked(e.selector), e.requested_path, e.library}
				}
				return
			}
		}
	}

	info.complete = true
	m: Manifest
	found := false
	if dir, ok := installed_dir(r.install_root, r.state, n.locked); ok {
		m, found, info.manifest_error = read_author_manifest(dir, n.locked.name)
	} else {
		m, found, info.manifest_error = read_manifest_at(src, n.locked.name, n.route, r.offline)
	}
	// An importer that chooses its own package directory does not need a valid manifest.
	if !found || info.manifest_error != "" {
		return
	}
	info.has_manifest = true
	info.package_path = m.package_path
	info.contracts = library_contracts(m)
	info.requests = m.dependencies[:]
	if len(m.tools) > 0 {
		debug("%s declares tools; mead installs only the project's own tools", n.route)
	}
	if len(m.overrides) > 0 {
		debug("%s declares overrides; only the starting manifest's overrides apply", n.route)
	}
	return
}

// Reads the author manifest of a commit without exporting its tree.
read_manifest_at :: proc(src: Locked_Source, name, route: string, offline: bool) -> (m: Manifest, found: bool, err: string) {
	repo, ferr := ensure_commit(src, offline)
	if ferr != "" {
		die("%s: %s", route, ferr)
	}
	text: string
	if text, found = git_show_file(repo, src.commit, MANIFEST_FILE); found {
		m, err = parse_manifest(text, fmt.aprintf("%s/%s", name, MANIFEST_FILE))
	}
	return
}

// Decides which package directory every name refers to.
@(private = "file")
bind_packages :: proc(r: ^Resolver, route: string, imports: []Locked_Import, targets: []int) {
	for &e, i in imports {
		n := &r.graph.nodes[targets[i]]
		if n.manifest_error != "" {
			if e.requested_path == "" {
				die("cannot read the author manifest of %s -> %s: %s\nSet `path=` on the dependency to choose its package directory yourself.", route, e.name, n.manifest_error)
			}
			warn("ignoring the invalid author manifest of %q: %s", e.name, n.manifest_error)
		}
		if e.library == "" {
			e.package_path = e.requested_path != "" ? e.requested_path : n.locked.package_path
			continue
		}
		contract := find_library(n.locked.libraries, e.library)
		if contract == nil {
			info := author_info(r, targets[i], false)
			contract = find_library(info.contracts, e.library)
			if contract == nil && !info.complete {
				info = author_info(r, targets[i], true)
				contract = find_library(info.contracts, e.library)
			}
			if contract == nil {
				names: [dynamic]string
				for c in info.contracts {
					append(&names, c.target.name)
				}
				die("%s -> %s: the author's manifest has no library target %q with an `abi`%s", route, e.name, e.library, len(names) > 0 ? fmt.aprintf(" (it has: %s)", strings.join(names[:], ", ")) : "")
			}
			libraries := make([]Locked_Library, len(n.locked.libraries) + 1)
			copy(libraries, n.locked.libraries)
			libraries[len(libraries) - 1] = contract^
			n.locked.libraries = libraries
		}
		e.package_path = contract.abi.bindings
	}
}

find_library :: proc(libraries: []Locked_Library, name: string) -> ^Locked_Library {
	for &l in libraries {
		if l.target.name == name {
			return &l
		}
	}
	return nil
}

// Repositories cannot depend on each other in a circle.
@(private = "file")
check_cycles :: proc(r: ^Resolver) {
	Mark :: enum {
		New,
		Active,
		Done,
	}
	visit :: proc(r: ^Resolver, marks: []Mark, index: int, route: string) {
		marks[index] = .Active
		n := r.graph.nodes[index]
		for target, i in n.targets {
			next := strings.concatenate({route, " -> ", n.locked.imports[i].name})
			switch marks[target] {
			case .Active:
				die("dependency cycle: %s returns to %q\n  (%s)", next, r.graph.nodes[target].locked.name, r.graph.nodes[target].locked.source.git)
			case .New:
				visit(r, marks, target, next)
			case .Done:
			}
		}
		marks[index] = .Done
	}
	marks := make([]Mark, len(r.graph.nodes))
	for n, i in r.graph.nodes {
		if marks[i] == .New {
			visit(r, marks, i, n.route)
		}
	}
}
