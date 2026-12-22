package mead

import "core:fmt"
import "core:odin/tokenizer"
import "core:os"
import "core:strconv"
import "core:strings"

/*
The compiler adapter. Stock Odin resolves an unprefixed import relative to the
importing file, so mead builds a generated copy of the project and its
dependencies under .mead/build/ and rewrites only import literals that exactly
match declared dependency names. Developer and installed sources stay unchanged.
*/

// One replaced import literal, for mapping compiler diagnostics back.
Import_Edit :: struct {
	line:    int,
	column:  int,
	old_len: int,
	new_len: int,
}

Build_View :: struct {
	// The generated project copy.
	root:         string,
	// The directory the generated copy maps back to.
	original:     string,
	edits:        map[string][dynamic]Import_Edit,
	// Set when the copy's deps/ exists nowhere else, so its paths stay as they are.
	keep_deps:    bool,
	// Leaves ambiguous names alone instead of stopping, for copies that follow unsaved edits.
	lenient:      bool,
}

// The names visible in one dependency scope, mapped to package directories in the view.
Name_Scope :: struct {
	names:        map[string]string,
	// In a scope without an author manifest, a local package with the same name wins.
	prefer_local: bool,
	// Library target names that foreign imports can use, mapped to files in the view.
	foreign_names: map[string]string,
	// Describes the scope in ambiguity errors.
	owner:        string,
}

// The scope of the files below one directory of a view.
View_Scope :: struct {
	dir:      string,
	// Whether the scope ends at subdirectories.
	only_dir: bool,
	scope:    Name_Scope,
}

// One import literal and its replacement text.
Import_Replacement :: struct {
	offset, length: int,
	text:           string,
	line, column:   int,
	// The declared name, and whether mead had to add it as an alias.
	name:           string,
	added_alias:    bool,
}

@(private = "file")
excluded_top_level := []string{"deps", ".mead", ".git", ".hg", ".jj", ".svn"}

project_filter :: proc(rel: string, is_dir: bool) -> bool {
	if strings.contains_rune(rel, '/') {
		return true
	}
	for name in excluded_top_level {
		if rel == name {
			return false
		}
	}
	return true
}

@(private = "file")
vcs_filter :: proc(rel: string, is_dir: bool) -> bool {
	return rel != ".git"
}

// Creates the generated build copy for a project and rewrites dependency imports.
create_build_view :: proc(project_root: string, view_dir: string, imports: []Locked_Import, nodes: []Locked_Dependency, libraries: []Built_Library, lenient := false) -> Build_View {
	view := Build_View{root = join(view_dir, "project"), original = project_root, lenient = lenient}
	remove_tree(view_dir)
	copy_tree(view.root, project_root, project_filter)
	for n in nodes {
		copy_tree(join(view.root, "deps", n.name), join(project_root, "deps", n.name), vcs_filter)
	}
	place_libraries(view.root, libraries)
	rewrite_imports(&view, "the project", imports, nodes)
	return view
}

// Rewrites the imports of a copy whose dependencies are in place under deps/.
rewrite_imports :: proc(view: ^Build_View, owner: string, imports: []Locked_Import, nodes: []Locked_Dependency) {
	scopes := view_scopes(view.root, owner, imports, nodes)
	for rel in walk_files(view.root, ".odin") {
		path := join(view.root, rel)
		rewrite_file(view, path, find_scope(scopes, path)^)
	}
}

// Lists which names each part of a view can import.
view_scopes :: proc(view_root: string, owner: string, imports: []Locked_Import, nodes: []Locked_Dependency) -> []View_Scope {
	bind :: proc(view_root: string, imports: []Locked_Import) -> map[string]string {
		names := make(map[string]string)
		for e in imports {
			names[e.name] = join(view_root, "deps", e.dependency, e.package_path)
		}
		return names
	}
	out: [dynamic]View_Scope
	root_names := bind(view_root, imports)
	append(&out, View_Scope{dir = view_root, scope = {names = root_names, owner = owner}})
	for n in nodes {
		scope := Name_Scope{names = root_names, prefer_local = true, owner = fmt.aprintf("dependency %q", n.name)}
		if n.author_manifest {
			scope.names, scope.prefer_local = bind(view_root, n.imports), false
		}
		dir := join(view_root, "deps", n.name)
		append(&out, View_Scope{dir = dir, scope = scope})
		// Only a library's own bindings package can name it in a foreign import.
		for l in n.libraries {
			bindings := join(dir, l.abi.bindings)
			file := join(view_root, "deps", library_dir(n.name, l.target.name), output_name(l.target.name, target_kind(l.target)))
			found := false
			for &s in out {
				if s.only_dir && s.dir == bindings {
					s.scope.foreign_names[l.target.name] = file
					found = true
				}
			}
			if !found {
				library_scope := scope
				library_scope.foreign_names = make(map[string]string)
				library_scope.foreign_names[l.target.name] = file
				append(&out, View_Scope{dir = bindings, only_dir = true, scope = library_scope})
			}
		}
	}
	return out[:]
}

// Finds the innermost scope that covers a file.
find_scope :: proc(scopes: []View_Scope, path: string) -> ^Name_Scope {
	best: ^View_Scope
	for &s in scopes {
		if s.only_dir ? os.dir(path) != s.dir : !path_within(s.dir, path) {
			continue
		}
		if best == nil || len(s.dir) > len(best.dir) || (len(s.dir) == len(best.dir) && s.only_dir) {
			best = &s
		}
	}
	return best != nil ? &best.scope : nil
}

silent_error :: proc(pos: tokenizer.Pos, msg: string, args: ..any) {}

// Returns the value of an Odin string literal, or false if it cannot name a dependency.
literal_value :: proc(text: string) -> (string, bool) {
	if len(text) < 2 {
		return "", false
	}
	if text[0] == '`' {
		return text[1:len(text) - 1], true
	}
	value, _, err := strconv.unquote_string(text)
	return value, err == nil
}

// The quoted import literal that reaches a target from a file.
import_path :: proc(file, target: string) -> string {
	rel := relative_path(os.dir(file), target)
	if !strings.has_prefix(rel, ".") {
		rel = strings.concatenate({"./", rel})
	}
	return strings.concatenate({"\"", rel, "\""})
}

@(private = "file")
rewrite_file :: proc(view: ^Build_View, path: string, scope: Name_Scope) {
	if len(scope.names) == 0 && len(scope.foreign_names) == 0 {
		return
	}
	src, ok := read_file(path)
	if !ok {
		die("cannot read %s", path)
	}
	replacements, ambiguous := find_replacements(path, src, scope)
	if ambiguous != nil && !view.lenient {
		original := original_path(view, path)
		die("%s:%d:%d: import %q is ambiguous in %s: it names a declared dependency and the local package %s/%s. Rename the dependency in meade.kdl, or import the local package as \"./%s\".",
			original, ambiguous.line, ambiguous.column, ambiguous.name, scope.owner, os.dir(original), ambiguous.name, ambiguous.name)
	}
	if len(replacements) == 0 {
		return
	}
	edits: [dynamic]Import_Edit
	for r in replacements {
		append(&edits, Import_Edit{r.line, r.column, r.length, len(r.text)})
	}
	// Remove first, so a symlinked file never writes through to its target.
	os.remove(path)
	if err := os.write_entire_file(path, apply_replacements(src, replacements)); err != nil {
		die("cannot write %s: %s", path, os.error_string(err))
	}
	view.edits[path] = edits
}

apply_replacements :: proc(src: string, replacements: []Import_Replacement) -> string {
	b := strings.builder_make()
	last := 0
	for r in replacements {
		strings.write_string(&b, src[last:r.offset])
		strings.write_string(&b, r.text)
		last = r.offset + r.length
	}
	strings.write_string(&b, src[last:])
	return strings.to_string(b)
}

// Finds the import literals of a file in a view that name dependencies or
// libraries. An ambiguous name is reported and left out.
find_replacements :: proc(path, src: string, scope: Name_Scope) -> (found: []Import_Replacement, ambiguous: ^Import_Replacement) {
	t: tokenizer.Tokenizer
	tokenizer.init(&t, src, path, silent_error)
	replacements: [dynamic]Import_Replacement
	prev: tokenizer.Token_Kind
	for {
		tok := tokenizer.scan(&t)
		if tok.kind == .EOF {
			break
		}
		if tok.kind == .Comment {
			continue
		}
		is_foreign := prev == .Foreign
		prev = tok.kind
		if tok.kind != .Import {
			continue
		}
		lit := tokenizer.scan(&t)
		has_alias := false
		if lit.kind == .Ident {
			has_alias = true
			lit = tokenizer.scan(&t)
		}
		prev = lit.kind
		if is_foreign {
			// foreign import name "path" or foreign import name { "path", ... }
			in_list := lit.kind == .Open_Brace
			for lit.kind != .EOF && lit.kind != .Close_Brace {
				if value, vok := literal_value(lit.text); lit.kind == .String && vok {
					if target, known := scope.foreign_names[value]; known {
						r := Import_Replacement{lit.pos.offset, len(lit.text), import_path(path, target), lit.pos.line, lit.pos.column, value, !has_alias}
						if !has_alias {
							r.text = strings.concatenate({value, " ", r.text})
						}
						append(&replacements, r)
					}
				}
				if !in_list {
					break
				}
				lit = tokenizer.scan(&t)
			}
			continue
		}
		if lit.kind != .String {
			continue
		}
		value, vok := literal_value(lit.text)
		if !vok {
			continue
		}
		target, is_dep := scope.names[value]
		if !is_dep {
			continue
		}
		if os.is_directory(join(os.dir(path), value)) {
			if scope.prefer_local {
				debug("%s:%d: %q names a local package; leaving it unchanged", path, lit.pos.line, value)
			} else if ambiguous == nil {
				ambiguous = new_clone(Import_Replacement{line = lit.pos.line, column = lit.pos.column, name = value})
			}
			continue
		}
		r := Import_Replacement{lit.pos.offset, len(lit.text), import_path(path, target), lit.pos.line, lit.pos.column, value, !has_alias}
		// Odin names an unaliased import after its last path component, so the
		// generated path needs the dependency name as an explicit alias.
		if !has_alias {
			r.text = strings.concatenate({value, " ", r.text})
		}
		append(&replacements, r)
	}
	return replacements[:], ambiguous
}

original_path :: proc(view: ^Build_View, generated: string) -> string {
	if view.keep_deps && path_within(join(view.root, "deps"), generated) {
		return generated
	}
	if path_within(view.root, generated) {
		return strings.concatenate({view.original, generated[len(view.root):]})
	}
	return generated
}

// Rewrites generated paths in compiler output to original paths, and shifts
// columns on lines whose import literal changed length.
map_diagnostics :: proc(view: ^Build_View, text: string) -> string {
	b := strings.builder_make()
	rest := text
	for {
		i := strings.index(rest, view.root)
		if i < 0 {
			strings.write_string(&b, rest)
			break
		}
		strings.write_string(&b, rest[:i])
		j := i
		for j < len(rest) && rest[j] != '(' && rest[j] != ':' && rest[j] != '\n' && rest[j] != ' ' && rest[j] != '\'' && rest[j] != '"' {
			j += 1
		}
		generated := rest[i:j]
		original := original_path(view, generated)
		strings.write_string(&b, original)
		rest = rest[j:]
		// Diagnostics use path(line:column).
		edits, has_edits := view.edits[generated]
		if !has_edits || original == generated || !strings.has_prefix(rest, "(") {
			continue
		}
		close := strings.index_byte(rest, ')')
		if close < 0 {
			continue
		}
		parts := strings.split(rest[1:close], ":")
		if len(parts) != 2 {
			continue
		}
		line, lok := strconv.parse_int(parts[0])
		col, cok := strconv.parse_int(parts[1])
		if !lok || !cok {
			continue
		}
		for e in edits {
			if e.line == line && col >= e.column + e.new_len {
				col -= e.new_len - e.old_len
			} else if e.line == line && col > e.column {
				col = e.column
			}
		}
		fmt.sbprintf(&b, "(%d:%d)", line, col)
		rest = rest[close + 1:]
	}
	return strings.to_string(b)
}
