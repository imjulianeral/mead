package mead

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

cmd_init :: proc(args: []string) {
	name := ""
	for a in args {
		if strings.has_prefix(a, "-") {
			die("unknown option %q for init", a)
		}
		if name != "" {
			die("init takes at most one argument: the package name")
		}
		name = a
	}
	cwd, _ := os.get_working_directory(context.allocator)
	path := join(cwd, MANIFEST_FILE)
	if os.exists(path) {
		die("%s already exists", path)
	}
	if name == "" {
		name = identifier_from(os.base(cwd))
	}
	b := strings.builder_make()
	fmt.sbprintf(&b, "schema %d\n\npackage %s version=\"0.1.0\"\n", SCHEMA_VERSION, quote(name))
	if os.is_directory(join(cwd, "src")) && validate_dependency_name(name) == "" {
		fmt.sbprintf(&b, "\ntargets {{\n    target %s kind=\"executable\" path=\"src\"\n}}\n", quote(name))
	}
	text := strings.to_string(b)
	if _, err := parse_manifest(text, MANIFEST_FILE); err != "" {
		die("cannot create a valid manifest: %s", err)
	}
	write_file_atomic(path, text)
	ensure_gitignore(cwd)
	info("created %s", path)
}

@(private = "file")
quote :: proc(s: string) -> string {
	return fmt.aprintf("%q", s)
}

// Derives a valid dependency or package name from free text such as a repository name.
identifier_from :: proc(s: string) -> string {
	b := strings.builder_make()
	for c in s {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_':
			strings.write_rune(&b, c)
		case '-', '.', ' ':
			strings.write_byte(&b, '_')
		}
	}
	out := strings.to_string(b)
	if out == "" || (out[0] >= '0' && out[0] <= '9') {
		out = strings.concatenate({"pkg_", out})
	}
	return out
}

// mead add <git-url> [--as <name>] (--tag|--branch|--rev|--release) <value> [--path <dir>] [--tool [--target <name>]]
cmd_add :: proc(args: []string) {
	url, alias, path, target := "", "", "", ""
	library, distribution := "", ""
	is_tool := false
	sel: Selector
	version_source, prereleases := "", false
	set_selector :: proc(sel: ^Selector, kind: Selector_Kind, value: string) {
		if sel.kind != .None {
			die("choose exactly one of --tag, --branch, --rev, --release, or --version")
		}
		sel^ = {kind = kind, value = value}
	}
	i := 0
	next_value :: proc(args: []string, i: ^int) -> string {
		if i^ + 1 >= len(args) {
			die("%s needs a value", args[i^])
		}
		i^ += 1
		return args[i^]
	}
	for ; i < len(args); i += 1 {
		a := args[i]
		switch a {
		case "--as":      alias = next_value(args, &i)
		case "--tag":     set_selector(&sel, .Tag, next_value(args, &i))
		case "--branch":  set_selector(&sel, .Branch, next_value(args, &i))
		case "--rev":     set_selector(&sel, .Rev, next_value(args, &i))
		case "--release": set_selector(&sel, .Release, next_value(args, &i))
		case "--version": set_selector(&sel, .Version, next_value(args, &i))
		case "--version-source": version_source = next_value(args, &i)
		case "--prereleases":    prereleases = true
		case "--library":        library = next_value(args, &i)
		case "--distribution":   distribution = next_value(args, &i)
		case "--path":    path = next_value(args, &i)
		case "--target":  target = next_value(args, &i)
		case "--tool":    is_tool = true
		case:
			if strings.has_prefix(a, "-") {
				die("unknown option %q for add", a)
			}
			if url != "" {
				die("add takes one Git URL")
			}
			url = a
		}
	}
	if url == "" {
		die("usage: mead add <git-url> --as <name> (--tag <tag> | --branch <branch> | --rev <commit> | --release <tag> | --version <range>)")
	}
	if sel.kind == .None {
		die("choose a revision with --tag, --branch, --rev, --release, or --version (see `mead versions %s`)", url)
	}
	if verr := validate_git_url(url); verr != "" {
		die("git origin %q: %s", url, verr)
	}
	if alias == "" {
		alias = identifier_from(os.base(strings.trim_suffix(strings.trim_right(url, "/"), ".git")))
		info("using the name %q (choose another with --as)", alias)
	}
	if is_tool && path != "" {
		die("--path applies to dependencies; a tool uses its author's target path")
	}
	if !is_tool && target != "" {
		die("--target applies to tools; add --tool")
	}
	if !is_tool && distribution != "" {
		die("--distribution applies to tools; add --tool")
	}
	if is_tool && library != "" {
		die("--library applies to dependencies")
	}
	if sel.kind != .Version && (version_source != "" || prereleases) {
		die("--version-source and --prereleases apply to --version")
	}
	if sel.kind == .Version {
		sel.version_source = version_source != "" ? version_source : "tags"
		sel.prereleases = prereleases
	}

	root := find_project_root()
	project_lock := lock_project(root)
	defer lock_release(project_lock)
	manifest_file := join(root, MANIFEST_FILE)
	m := load_manifest(manifest_file)
	if is_tool {
		if find_tool(&m, alias) != nil {
			die("tool %q already exists in meade.kdl", alias)
		}
	} else if find_dependency(&m, alias) != nil {
		die("dependency %q already exists in meade.kdl", alias)
	}

	extra: [dynamic]string
	line: string
	if is_tool {
		append(&extra, "distribution", distribution != "" ? distribution : "build")
		if target != "" && target != alias {
			append(&extra, "target", target)
		}
		line = format_declaration("tool", alias, url, sel, extra[:])
	} else {
		if path != "" {
			append(&extra, "path", path)
		}
		if library != "" {
			append(&extra, "library", library)
		}
		line = format_declaration("dependency", alias, url, sel, extra[:])
	}
	text := insert_into_block(m, is_tool ? "tools" : "dependencies", line)
	if _, err := parse_manifest(text, MANIFEST_FILE); err != "" {
		die("%s", err)
	}

	// Check that the selection exists before recording it.
	if sel.kind != .Rev {
		src, err := resolve_selector(url, sel)
		if err != "" {
			die("%s", err)
		}
		info("%s %s %q resolves to %s%s", alias, SELECTOR_NAMES[sel.kind], sel.value, short_commit(src.commit), sel.kind == .Version ? fmt.aprintf(" (%s)", src.ref) : "")
	}
	write_file_atomic(manifest_file, text)
	info("added %s %q to meade.kdl; run `mead install`", is_tool ? "tool" : "dependency", alias)
}

cmd_versions :: proc(args: []string) {
	if len(args) != 1 || strings.has_prefix(args[0], "-") {
		die("usage: mead versions <git-url>")
	}
	url := args[0]
	if verr := validate_git_url(url); verr != "" {
		die("git origin %q: %s", url, verr)
	}
	refs, err := git_ls_remote(url)
	if err != "" {
		die("%s", err)
	}
	tag_commits: map[string]string
	Tag :: struct {
		name, ref, commit: string,
		version:           Semver,
		is_version:        bool,
	}
	version_tags, other_tags: [dynamic]Tag
	Branch :: struct {
		name, ref, commit: string,
	}
	branches: [dynamic]Branch
	for r in refs.refs {
		switch {
		case strings.has_prefix(r.name, "refs/tags/"):
			name := r.name[len("refs/tags/"):]
			commit := remote_ref_commit(r)
			tag_commits[name] = commit
			v, is_version := parse_semver(name)
			t := Tag{name, r.name, commit, v, is_version}
			append(is_version ? &version_tags : &other_tags, t)
		case strings.has_prefix(r.name, "refs/heads/"):
			append(&branches, Branch{r.name[len("refs/heads/"):], r.name, r.object})
		}
	}
	slice.sort_by(version_tags[:], proc(a, b: Tag) -> bool {return semver_less(b.version, a.version)})
	slice.sort_by(other_tags[:], proc(a, b: Tag) -> bool {return a.name < b.name})
	slice.sort_by(branches[:], proc(a, b: Branch) -> bool {return a.name < b.name})

	if gh, is_github := parse_github_url(url); is_github {
		releases, rerr := github_releases(gh)
		fmt.println("GitHub releases (select with release=\"<tag>\"):")
		if rerr != "" {
			fmt.printfln("  unavailable: %s", rerr)
		} else if len(releases) == 0 {
			fmt.println("  none")
		}
		described := false
		for r in releases {
			status := r.draft ? "draft" : (r.prerelease ? "prerelease" : "stable")
			commit := tag_commits[r.tag_name]
			fmt.printfln("  %-24s %-10s id=%d commit=%s%s", r.tag_name, status, r.id, commit != "" ? short_commit(commit) : "(tag not found)", r.name != "" && r.name != r.tag_name ? fmt.aprintf("  %q", r.name) : "")
			contracts: map[string]string
			if !described && len(r.assets) > 0 && !r.draft && commit != "" {
				// Reading a manifest fetches its commit, so only the newest release is described.
				described = true
				contracts = asset_contracts(url, r.tag_name, commit)
			}
			for a in r.assets {
				contract, known := contracts[a.name]
				metadata := known ? contract : contracts != nil ? "none" : "not checked"
				digest := a.digest != "" ? a.digest : "no digest"
				fmt.printfln("      asset %s id=%d %d bytes %s; target metadata: %s", a.name, a.id, a.size, digest, metadata)
			}
		}
		fmt.println()
	}

	fmt.println("Version tags (select with tag=\"<tag>\"):")
	if len(version_tags) == 0 {
		fmt.println("  none")
	}
	for t in version_tags {
		fmt.printfln("  %-24s %-10s %s  %s", t.name, t.version.pre != "" ? "prerelease" : "stable", short_commit(t.commit), t.ref)
	}
	fmt.println()
	fmt.println("Other tags:")
	if len(other_tags) == 0 {
		fmt.println("  none")
	}
	for t in other_tags {
		fmt.printfln("  %-24s %s  %s", t.name, short_commit(t.commit), t.ref)
	}
	fmt.println()
	fmt.println("Branches (select with branch=\"<name>\"):")
	for b in branches {
		default_mark := b.ref == refs.head ? "  (default)" : ""
		fmt.printfln("  %-24s %s  %s%s", b.name, short_commit(b.commit), b.ref, default_mark)
	}
}

// Maps asset names to the platforms that the author's manifest declares for them.
@(private = "file")
asset_contracts :: proc(url, tag, commit: string) -> map[string]string {
	out := make(map[string]string)
	src := Locked_Source{git = url, ref = strings.concatenate({"refs/tags/", tag}), commit = commit, object_format = object_format_for(commit)}
	repo, ferr := ensure_commit(src, false)
	if ferr != "" {
		debug("%s", ferr)
		return out
	}
	text, found := git_show_file(repo, commit, MANIFEST_FILE)
	m, err := parse_manifest(text, MANIFEST_FILE)
	if !found || err != "" {
		return out
	}
	for t in m.targets {
		for a in t.assets {
			out[a.name] = fmt.aprintf("target %s for %s/%s%s%s", t.name, a.os, a.arch, a.libc != "" ? "/" : "", a.libc)
		}
	}
	return out
}

cmd_update :: proc(args: []string) {
	opts := Install_Options{}
	names: [dynamic]string
	for a in args {
		switch a {
		case "--offline":
			die("update resolves selections at their origins and cannot run offline")
		case:
			if strings.has_prefix(a, "-") {
				die("unknown option %q for update", a)
			}
			append(&names, a)
		}
	}
	root := find_project_root()
	m := load_manifest(join(root, MANIFEST_FILE))
	lock, _ := load_lockfile(root)
	for n in names {
		if find_dependency(&m, n) == nil && find_tool(&m, n) == nil && find_node(lock.dependencies, n) == nil {
			die("neither meade.kdl nor mead.lock has a dependency or tool named %q", n)
		}
	}
	opts.update = names[:]
	opts.update_all = len(names) == 0
	install(opts)
}

cmd_install :: proc(args: []string) {
	opts := Install_Options{}
	for a in args {
		switch a {
		case "--locked":  opts.locked = true
		case "--offline": opts.offline = true
		case:
			die("unknown argument %q for install", a)
		}
	}
	install(opts)
}

cmd_exec :: proc(args: []string) {
	if len(args) == 0 {
		die("usage: mead exec <tool> -- <arguments>")
	}
	name := args[0]
	rest := args[1:]
	if len(rest) > 0 && rest[0] == "--" {
		rest = rest[1:]
	}
	root := find_project_root()
	m := load_manifest(join(root, MANIFEST_FILE))
	if find_tool(&m, name) == nil {
		die("meade.kdl declares no tool named %q", name)
	}
	state := load_state(root)
	t := find_installed_tool(&state, name)
	exe := ""
	if t != nil {
		// Stay correct when the project directory has moved since the installation.
		exe = join(root, relative_path(state.project_root, t.executable))
	}
	if t == nil || !os.is_file(exe) {
		die("tool %q is not installed; run `mead install`", name)
	}
	cmd: [dynamic]string
	append(&cmd, exe)
	append(&cmd, ..rest)
	os.exit(run_inherit(cmd[:]))
}

cmd_tree :: proc(args: []string) {
	if len(args) > 0 {
		die("tree takes no arguments")
	}
	root := find_project_root()
	m := load_manifest(join(root, MANIFEST_FILE))
	lock, has_lock := load_lockfile(root)
	title := m.package_name != "" ? m.package_name : os.base(root)
	if m.package_version != "" {
		fmt.printfln("%s %s", title, m.package_version)
	} else {
		fmt.println(title)
	}
	total := len(m.dependencies) + len(m.tools)
	index := 0
	shown: map[string]bool
	for d in m.dependencies {
		e := Locked_Import{name = d.name, git = d.git, selector = selector_to_locked(d.selector), library = d.library, package_path = d.path != "" ? d.path : "?"}
		if locked := find_import(lock.imports, d.name); locked != nil {
			e.dependency, e.package_path = locked.dependency, locked.package_path
		}
		print_tree_import(e, lock.dependencies, lock.overrides, "", index == total - 1, &shown)
		index += 1
	}
	for t in m.tools {
		lt: ^Locked_Tool
		if has_lock {
			lt = find_locked_tool(&lock, t.name)
		}
		identity := lt != nil ? short_commit(lt.source.commit) : "not locked"
		last := index == total - 1
		fmt.printfln("%stool %s  %s  %s -> %s  target=%s", last ? "└── " : "├── ", t.name, t.git, selector_label(selector_to_locked(t.selector)), identity, t.target)
		if lt != nil {
			tool_shown: map[string]bool
			for e, i in lt.imports {
				print_tree_import(e, lt.dependencies, nil, last ? "    " : "│   ", i == len(lt.imports) - 1, &tool_shown)
			}
		}
		index += 1
	}
}

// Prints one bare name and, the first time its repository appears, what it depends on.
@(private = "file")
print_tree_import :: proc(e: Locked_Import, nodes: []Locked_Dependency, overrides: []Locked_Override, prefix: string, last: bool, shown: ^map[string]bool) {
	n := find_node(nodes, e.dependency)
	git, sel := e.git, e.selector
	identity, note := "not locked", ""
	if n != nil {
		overridden: bool
		git, sel, overridden = apply_override(overrides, git, sel)
		identity = short_commit(n.source.commit)
		if sel.kind == "version" && strings.has_prefix(n.source.ref, "refs/tags/") {
			identity = fmt.aprintf("%s %s", n.source.ref[len("refs/tags/"):], identity)
		}
		if overridden {
			note = "  (override)"
		}
		if e.library != "" {
			note = fmt.aprintf("  library=%s%s", e.library, note)
		}
	}
	repeated := n != nil && len(n.imports) > 0 && shown[n.name]
	fmt.printfln("%s%s%s  %s  %s -> %s  path=%s%s%s", prefix, last ? "└── " : "├── ", e.name, git, selector_label(sel), identity, e.package_path, note, repeated ? "  (dependencies shown above)" : "")
	if n == nil || repeated {
		return
	}
	shown[n.name] = true
	child_prefix := strings.concatenate({prefix, last ? "    " : "│   "})
	for child, i in n.imports {
		print_tree_import(child, nodes, overrides, child_prefix, i == len(n.imports) - 1, shown)
	}
}

cmd_env :: proc(args: []string) {
	if len(args) > 0 {
		die("env takes no arguments")
	}
	root := find_project_root()
	m := load_manifest(join(root, MANIFEST_FILE))
	state := load_state(root)
	lock, _ := load_lockfile(root)
	fmt.printfln("project  %s", root)
	fmt.printfln("cache    %s", cache_root())
	if path, ok := find_executable(get_env("MEAD_ODIN") != "" ? get_env("MEAD_ODIN") : "odin"); ok {
		fmt.printfln("odin     %s", absolute(path))
	} else {
		fmt.println("odin     not found")
	}
	fmt.println()
	fmt.println("Dependency bindings:")
	if len(m.dependencies) == 0 {
		fmt.println("  none")
	}
	for d in m.dependencies {
		inst := find_installed_binding(&state, d.name)
		if inst == nil {
			fmt.printfln("  %-16s not installed", d.name)
			continue
		}
		fmt.printfln("  %-16s %s  (%s)", d.name, inst.package_dir, short_commit(inst.commit))
	}
	fmt.println()
	fmt.println("Tools:")
	if len(m.tools) == 0 {
		fmt.println("  none")
	}
	for t in m.tools {
		inst := find_installed_tool(&state, t.name)
		if inst == nil {
			fmt.printfln("  %-16s not installed", t.name)
			continue
		}
		fmt.printfln("  %-16s %s  (%s)", t.name, inst.executable, short_commit(inst.commit))
	}
	if !has_libraries(lock.dependencies) {
		return
	}
	fmt.println()
	fmt.println("Compiled libraries:")
	for n in lock.dependencies {
		for l in n.libraries {
			fmt.printfln("  %-16s %s", l.target.name, join(root, "deps", library_dir(n.name, l.target.name), output_name(l.target.name, target_kind(l.target))))
			if l.abi.init != "" || l.abi.shutdown != "" {
				fmt.printfln("  %-16s init=%s shutdown=%s", "", l.abi.init != "" ? l.abi.init : "none", l.abi.shutdown != "" ? l.abi.shutdown : "none")
			}
			fmt.printfln("  %-16s returned memory is freed by: %s", "", l.abi.memory == "none" ? "nobody (it returns none)" : l.abi.memory)
		}
	}
}
