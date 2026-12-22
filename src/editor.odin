package mead

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

/*
Editor integration. OLS resolves imports like the compiler, so it cannot
resolve bare dependency names. `mead lsp` runs OLS on a generated copy of the
project under .mead/editor/, the same copy that a build uses, and translates
the protocol between that copy and the original files: document text, URIs,
paths, and the columns on rewritten import lines. Unsaved text is rewritten in
memory, and saved files are copied when they change.

The server keeps running, so each message allocates from an arena that is freed
afterwards. State that outlives a message uses the heap and is freed explicitly.
Nothing here may call die after the server has started.
*/

EDITOR_VIEW :: "editor"

// What `mead editor-view` prints for `mead lsp`.
@(private = "file")
Editor_Scope :: struct {
	dir:           string            `json:"dir"`,
	only_dir:      bool              `json:"only_dir"`,
	names:         map[string]string `json:"names"`,
	foreign_names: map[string]string `json:"foreign_names"`,
	prefer_local:  bool              `json:"prefer_local"`,
}

// Generates the editor's copy and prints its scopes. It runs as a separate
// process, so that an invalid manifest cannot stop a running editor session.
cmd_editor_view :: proc(args: []string) {
	root := find_project_root()
	imports: []Locked_Import
	nodes: []Locked_Dependency
	libraries: []Built_Library
	project_lock := lock_project(root)
	defer lock_release(project_lock)
	if len(args) == 0 {
		m := load_manifest(join(root, MANIFEST_FILE))
		imports, nodes = installed_graph(root, &m)
		libraries = installed_libraries(root, nodes)
	} else if args[0] != "--without-dependencies" {
		die("unknown argument %q for editor-view", args[0])
	}
	view := create_build_view(root, join(root, ".mead", EDITOR_VIEW), imports, nodes, libraries, lenient = true)
	out: [dynamic]Editor_Scope
	for s in view_scopes(view.root, "the project", imports, nodes) {
		append(&out, Editor_Scope{s.dir, s.only_dir, s.scope.names, s.scope.foreign_names, s.scope.prefer_local})
	}
	fmt.print(to_json(out[:]))
}

@(private = "file")
Document :: struct {
	// The URI as the editor spells it.
	uri:       string,
	text:      string,
	rewritten: string,
	version:   i64,
	edits:     []Column_Edit,
}

// A rewritten import literal in LSP coordinates: zero-based lines and UTF-16 columns.
Column_Edit :: struct {
	line, start, old_len, new_len: int,
}

@(private = "file")
Pending :: struct {
	method: string,
	path:   string,
	// The server saw the original text for this request, so columns already match.
	raw:    bool,
}

@(private = "file")
File_Stamp :: struct {
	size:     i64,
	modified: time.Time,
}

@(private = "file")
Editor :: struct {
	mutex:       sync.Mutex,
	heap:        runtime.Allocator,
	// False outside a mead project, where every message passes through unchanged.
	active:      bool,
	root:        string,
	view:        string,
	scopes:      []View_Scope,
	scope_arena: virtual.Arena,
	documents:   map[string]^Document,
	pending:     map[string]Pending,
	files:       map[string]File_Stamp,
	graph_stamp: string,
	notice:      string,
	server_in:   ^os.File,
	// Both threads write to the editor.
	stdout_lock: sync.Mutex,
}

@(private = "file")
Outgoing :: struct {
	file: ^os.File,
	body: string,
}

// Messages that the current handler produced. They are written after it
// releases the state, because a full pipe in one direction must not stop the
// thread that empties the other.
@(private = "file", thread_local)
outbox: [dynamic]Outgoing

@(private = "file")
editor: Editor

// mead lsp [-- <arguments for ols>]
cmd_lsp :: proc(args: []string) {
	rest := args
	if len(rest) > 0 {
		if rest[0] != "--" {
			die("unknown argument %q for lsp (pass OLS arguments after --)", rest[0])
		}
		rest = rest[1:]
	}
	name := get_env("MEAD_OLS")
	if name == "" {
		name = "ols"
	}
	ols, found := find_executable(name)
	if !found {
		die("cannot find the Odin language server `%s` on PATH (set MEAD_OLS to its location)", name)
	}
	command: [dynamic]string
	append(&command, absolute(ols))
	append(&command, ..rest)

	server_stdin, to_server, err1 := os.pipe()
	from_server, server_stdout, err2 := os.pipe()
	if err1 != nil || err2 != nil {
		die("cannot create pipes for %s", ols)
	}
	process, err := os.process_start({command = command[:], stdin = server_stdin, stdout = server_stdout, stderr = os.stderr})
	if err != nil {
		die("cannot run %s: %s", ols, os.error_string(err))
	}
	os.close(server_stdin)
	os.close(server_stdout)

	editor.heap = context.allocator
	// Maps keep the allocator they start with, which must not be a message's arena.
	editor.documents = make(map[string]^Document)
	editor.pending = make(map[string]Pending)
	editor.files = make(map[string]File_Stamp)
	editor.server_in = to_server
	server_thread := thread.create_and_start_with_data(from_server, proc(data: rawptr) {
		read_messages((^os.File)(data), handle_server_message)
	})
	read_messages(os.stdin, handle_client_message)

	// The editor closed the connection or asked for the exit.
	os.close(editor.server_in)
	state, werr := os.process_wait(process, 5 * time.Second)
	if werr != nil {
		_ = os.process_kill(process)
		os.exit(1)
	}
	thread.join(server_thread)
	os.exit(state.exit_code)
}

// Message framing

@(private = "file")
read_messages :: proc(file: ^os.File, handle: proc(body: string) -> bool) {
	buffer: [dynamic]u8
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {
		return
	}
	chunk: [64 * 1024]u8
	for {
		length, start := message_header(string(buffer[:]))
		if start > 0 && len(buffer) >= start + length {
			keep_going: bool
			{
				context.allocator = virtual.arena_allocator(&arena)
				outbox = make([dynamic]Outgoing)
				keep_going = handle(string(buffer[start:start + length]))
				for m in outbox {
					write_message(m)
				}
				outbox = nil
			}
			virtual.arena_free_all(&arena)
			remove_range(&buffer, 0, start + length)
			if !keep_going {
				return
			}
			continue
		}
		n, err := os.read(file, chunk[:])
		if n <= 0 || err != nil {
			return
		}
		append(&buffer, ..chunk[:n])
	}
}

// Returns the body length and where the body starts, or 0 when the header is incomplete.
@(private = "file")
message_header :: proc(data: string) -> (length: int, start: int) {
	end := strings.index(data, "\r\n\r\n")
	if end < 0 {
		return 0, 0
	}
	header := data[:end]
	for line in strings.split_lines_iterator(&header) {
		colon := strings.index_byte(line, ':')
		if colon > 0 && strings.equal_fold(strings.trim_space(line[:colon]), "content-length") {
			length, _ = strconv.parse_int(strings.trim_space(line[colon + 1:]))
		}
	}
	return max(length, 0), end + 4
}

@(private = "file")
send :: proc(file: ^os.File, body: string) {
	append(&outbox, Outgoing{file, body})
}

@(private = "file")
write_message :: proc(m: Outgoing) {
	if m.file == os.stdout {
		sync.lock(&editor.stdout_lock)
	}
	os.write_string(m.file, fmt.aprintf("Content-Length: %d\r\n\r\n%s", len(m.body), m.body))
	if m.file == os.stdout {
		sync.unlock(&editor.stdout_lock)
	}
	free_all(context.temp_allocator)
}

@(private = "file")
send_value :: proc(file: ^os.File, v: json.Value) {
	b := strings.builder_make()
	write_json(&b, v)
	send(file, strings.to_string(b))
}

write_json :: proc(b: ^strings.Builder, v: json.Value) {
	switch x in v {
	case json.Null:
		strings.write_string(b, "null")
	case json.Integer:
		strings.write_i64(b, x)
	case json.Float:
		fmt.sbprintf(b, "%v", x)
	case json.Boolean:
		strings.write_string(b, x ? "true" : "false")
	case json.String:
		write_json_string(b, x)
	case json.Array:
		strings.write_byte(b, '[')
		for item, i in x {
			if i > 0 {
				strings.write_byte(b, ',')
			}
			write_json(b, item)
		}
		strings.write_byte(b, ']')
	case json.Object:
		strings.write_byte(b, '{')
		first := true
		for key, item in x {
			if !first {
				strings.write_byte(b, ',')
			}
			first = false
			write_json_string(b, key)
			strings.write_byte(b, ':')
			write_json(b, item)
		}
		strings.write_byte(b, '}')
	case nil:
		strings.write_string(b, "null")
	}
}

@(private = "file")
write_json_string :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for i in 0 ..< len(s) {
		switch c := s[i]; c {
		case '"':  strings.write_string(b, "\\\"")
		case '\\': strings.write_string(b, "\\\\")
		case '\n': strings.write_string(b, "\\n")
		case '\r': strings.write_string(b, "\\r")
		case '\t': strings.write_string(b, "\\t")
		case:
			if c < 0x20 {
				fmt.sbprintf(b, "\\u%04x", c)
			} else {
				strings.write_byte(b, c)
			}
		}
	}
	strings.write_byte(b, '"')
}

// Paths and URIs

uri_to_path :: proc(uri: string) -> (path: string, ok: bool) {
	if !strings.has_prefix(uri, "file://") {
		return "", false
	}
	rest := uri[len("file://"):]
	b := strings.builder_make()
	for i := 0; i < len(rest); i += 1 {
		if rest[i] == '%' && i + 2 < len(rest) {
			if v, hok := strconv.parse_u64_of_base(rest[i + 1:i + 3], 16); hok {
				strings.write_byte(&b, u8(v))
				i += 2
				continue
			}
		}
		strings.write_byte(&b, rest[i])
	}
	return strings.to_string(b), true
}

path_to_uri :: proc(path: string) -> string {
	b := strings.builder_make()
	strings.write_string(&b, "file://")
	for i in 0 ..< len(path) {
		switch c := path[i]; c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '/', '-', '_', '.', '~':
			strings.write_byte(&b, c)
		case:
			fmt.sbprintf(&b, "%%%02X", c)
		}
	}
	return strings.to_string(b)
}

@(private = "file")
rebase :: proc(path, from, to: string) -> (string, bool) {
	if from == "" || !path_within(from, path) {
		return path, false
	}
	return strings.concatenate({to, path[len(from):]}), true
}

@(private = "file")
to_view_path :: proc(path: string) -> string {
	out, _ := rebase(path, editor.root, editor.view)
	return out
}

@(private = "file")
client_uri :: proc(uri: string) -> string {
	path, ok := uri_to_path(uri)
	if !ok {
		return uri
	}
	original, inside := rebase(path, editor.view, editor.root)
	if !inside {
		return uri
	}
	if d, open := editor.documents[original]; open {
		return d.uri
	}
	return path_to_uri(original)
}

@(private = "file")
server_uri :: proc(uri: string) -> string {
	path, ok := uri_to_path(uri)
	if !ok {
		return uri
	}
	generated, inside := rebase(path, editor.root, editor.view)
	return inside ? path_to_uri(generated) : uri
}

// Columns

utf16_len :: proc(s: string) -> int {
	n := 0
	for r in s {
		n += r > 0xFFFF ? 2 : 1
	}
	return n
}

column_edits :: proc(src: string, replacements: []Import_Replacement, allocator := context.allocator) -> []Column_Edit {
	out := make([]Column_Edit, len(replacements), allocator)
	for r, i in replacements {
		line_start := strings.last_index_byte(src[:r.offset], '\n') + 1
		out[i] = {
			line    = r.line - 1,
			start   = utf16_len(src[line_start:r.offset]),
			old_len = utf16_len(src[r.offset:r.offset + r.length]),
			new_len = utf16_len(r.text),
		}
	}
	return out
}

// Maps a column to the other text. Inside a rewritten literal there is no exact
// counterpart, so the result is the literal's start, or its end for range ends.
map_column :: proc(edits: []Column_Edit, line, column: int, to_original: bool, is_end := false) -> int {
	// How much longer the rewritten line is, up to the current literal.
	shift := 0
	for e in edits {
		if e.line != line {
			continue
		}
		from, into := e.start, e.start + shift
		from_len, into_len := e.old_len, e.new_len
		if to_original {
			from, into = into, from
			from_len, into_len = into_len, from_len
		}
		if column <= from {
			break
		}
		if column < from + from_len {
			return into + (is_end ? into_len : 0)
		}
		shift += e.new_len - e.old_len
	}
	return to_original ? column - shift : column + shift
}

// Rewrites a document's text the way a build would.
@(private = "file")
rewrite_document :: proc(path, text: string) -> (string, []Column_Edit) {
	generated := to_view_path(path)
	scope := find_scope(editor.scopes, generated)
	if scope == nil || !strings.has_suffix(path, ".odin") {
		return text, nil
	}
	replacements, _ := find_replacements(generated, text, scope^)
	return apply_replacements(text, replacements), column_edits(text, replacements)
}

@(private = "file")
edits_of :: proc(path: string) -> []Column_Edit {
	if d, open := editor.documents[path]; open {
		return d.edits
	}
	if !path_within(editor.root, path) || !strings.has_suffix(path, ".odin") {
		return nil
	}
	text, ok := read_file(path)
	if !ok {
		return nil
	}
	_, edits := rewrite_document(path, text)
	return edits
}

// Turns generated import paths in the server's edits back into bare names.
@(private = "file")
restore_imports :: proc(path, text: string) -> string {
	generated := to_view_path(path)
	scope := find_scope(editor.scopes, generated)
	if scope == nil || !strings.contains(text, "import") {
		return text
	}
	aliased_by_mead: map[string]bool
	if d, open := editor.documents[path]; open {
		replacements, _ := find_replacements(generated, d.text, scope^)
		for r in replacements {
			aliased_by_mead[r.name] = r.added_alias
		}
	}
	out := text
	restore :: proc(text, file, name, target: string, drop_alias: bool) -> string {
		literal := import_path(file, target)
		quoted := strings.concatenate({"\"", name, "\""})
		result := text
		if drop_alias {
			result, _ = strings.replace_all(result, strings.concatenate({"import ", name, " ", literal}), strings.concatenate({"import ", quoted}))
		}
		// OLS names a new unaliased import after the generated path, so that name must stay.
		result, _ = strings.replace_all(result, strings.concatenate({"import ", literal}), strings.concatenate({"import ", os.base(target), " ", quoted}))
		result, _ = strings.replace_all(result, literal, quoted)
		return result
	}
	for name, target in scope.names {
		out = restore(out, generated, name, target, aliased_by_mead[name])
	}
	for name, target in scope.foreign_names {
		out = restore(out, generated, name, target, aliased_by_mead[name])
	}
	return out
}

// Keeping the generated copy current

@(private = "file")
stamp_of :: proc(path: string) -> (stamp: File_Stamp, ok: bool) {
	fi, err := os.stat(path, context.allocator)
	return {fi.size, fi.modification_time}, err == nil
}

@(private = "file")
current_graph_stamp :: proc() -> string {
	b := strings.builder_make()
	for file in ([]string{MANIFEST_FILE, LOCK_FILE, ".mead/state.json"}) {
		stamp, _ := stamp_of(join(editor.root, file))
		fmt.sbprintf(&b, "%v;", stamp)
	}
	return strings.to_string(b)
}

// Generates the copy again when the manifest, lockfile, or installation changed.
@(private = "file")
refresh_view :: proc() -> (changed: bool) {
	stamp := current_graph_stamp()
	if stamp == editor.graph_stamp {
		return false
	}
	delete(editor.graph_stamp, editor.heap)
	editor.graph_stamp = strings.clone(stamp, editor.heap)

	exe, eerr := os.get_executable_path(context.allocator)
	if eerr != nil {
		set_notice("cannot locate the running mead executable")
		return false
	}
	res := run_capture({exe, "-q", "editor-view"}, cwd = editor.root)
	if !res.ok {
		set_notice(strings.concatenate({strings.trim_space(res.stderr), "\nDependency names stay unresolved until this is fixed."}))
		res = run_capture({exe, "-q", "editor-view", "--without-dependencies"}, cwd = editor.root)
		if !res.ok {
			return false
		}
	}
	listed: []Editor_Scope
	if json.unmarshal_string(res.stdout, &listed) != nil {
		set_notice("mead could not read its own editor view")
		return false
	}
	virtual.arena_destroy(&editor.scope_arena)
	editor.scope_arena = {}
	if virtual.arena_init_growing(&editor.scope_arena) != nil {
		return false
	}
	editor.scopes = copy_scopes(listed, virtual.arena_allocator(&editor.scope_arena))
	for path in editor.files {
		delete(path, editor.heap)
	}
	clear(&editor.files)
	for path in project_files() {
		if s, ok := stamp_of(path); ok {
			editor.files[strings.clone(path, editor.heap)] = s
		}
	}
	return true
}

@(private = "file")
copy_scopes :: proc(listed: []Editor_Scope, allocator: runtime.Allocator) -> []View_Scope {
	context.allocator = allocator
	copy_names :: proc(names: map[string]string) -> map[string]string {
		out := make(map[string]string)
		for k, v in names {
			out[strings.clone(k)] = strings.clone(v)
		}
		return out
	}
	out := make([]View_Scope, len(listed))
	for s, i in listed {
		out[i] = {
			dir      = strings.clone(s.dir),
			only_dir = s.only_dir,
			scope    = {names = copy_names(s.names), foreign_names = copy_names(s.foreign_names), prefer_local = s.prefer_local, owner = "the project"},
		}
	}
	return out
}

@(private = "file")
set_notice :: proc(message: string) {
	delete(editor.notice, editor.heap)
	editor.notice = strings.clone(message, editor.heap)
}

@(private = "file")
project_files :: proc() -> [dynamic]string {
	out: [dynamic]string
	infos, err := os.read_all_directory_by_path(editor.root, context.allocator)
	if err != nil {
		return out
	}
	for fi in infos {
		path := join(editor.root, fi.name)
		if !project_filter(fi.name, true) {
			continue
		}
		if os.is_directory(path) {
			// The copy keeps a linked directory as a link, so its files are the originals.
			if is_symlink(path) {
				continue
			}
			for rel in walk_files(path) {
				append(&out, join(path, rel))
			}
		} else {
			append(&out, path)
		}
	}
	return out
}

// Finds where a project file's generated copy belongs. It reports false when
// a link leads out of the copy, because mead must not change files there.
@(private = "file")
copy_destination :: proc(path: string) -> (generated: string, ok: bool) {
	generated = to_view_path(path)
	root, _ := real_path(editor.root)
	dir := os.dir(generated)
	for !os.exists(dir) && dir != os.dir(dir) {
		dir = os.dir(dir)
	}
	dir, ok = real_path(dir)
	return generated, ok && path_within(join(root, ".mead", EDITOR_VIEW, "project"), dir)
}

// Copies project files that changed on disk since the last look.
@(private = "file")
sync_files :: proc() {
	present: map[string]bool
	for path in project_files() {
		present[path] = true
		stamp, ok := stamp_of(path)
		known, had := editor.files[path]
		if !ok || (had && known == stamp) {
			continue
		}
		generated, inside := copy_destination(path)
		if !inside {
			continue
		}
		text, rok := read_file(path)
		if !rok {
			continue
		}
		rewritten, _ := rewrite_document(path, text)
		os.make_directory_all(os.dir(generated))
		// Remove first, so a symlinked file never writes through to its target.
		os.remove(generated)
		if os.write_entire_file(generated, rewritten) != nil {
			continue
		}
		if !had {
			editor.files[strings.clone(path, editor.heap)] = stamp
		} else {
			editor.files[path] = stamp
		}
	}
	gone: [dynamic]string
	for path in editor.files {
		if !present[path] {
			append(&gone, path)
		}
	}
	for path in gone {
		if generated, inside := copy_destination(path); inside {
			os.remove(generated)
		}
		key, _ := delete_key(&editor.files, path)
		delete(key, editor.heap)
	}
}

// Messages from the editor

@(private = "file")
object_of :: proc(v: json.Value) -> json.Object {
	o, _ := v.(json.Object)
	return o
}

@(private = "file")
document_path :: proc(params: json.Object) -> string {
	path, _ := uri_to_path(json_str(object_of(params["textDocument"])["uri"]))
	return path
}

@(private = "file")
id_key :: proc(id: json.Value) -> string {
	b := strings.builder_make()
	write_json(&b, id)
	return strings.to_string(b)
}

@(private = "file")
store_document :: proc(path, uri, text: string, version: i64) -> ^Document {
	d, open := editor.documents[path]
	if !open {
		d = new(Document, editor.heap)
		editor.documents[strings.clone(path, editor.heap)] = d
		d.uri = strings.clone(uri, editor.heap)
	}
	rewritten, edits := rewrite_document(path, text)
	delete(d.text, editor.heap)
	delete(d.rewritten, editor.heap)
	delete(d.edits, editor.heap)
	d.text = strings.clone(text, editor.heap)
	d.rewritten = strings.clone(rewritten, editor.heap)
	d.edits = make([]Column_Edit, len(edits), editor.heap)
	copy(d.edits, edits)
	d.version = version
	return d
}

@(private = "file")
send_text :: proc(path: string, d: ^Document, text: string) {
	b := strings.builder_make()
	strings.write_string(&b, `{"jsonrpc":"2.0","method":"textDocument/didChange","params":{"textDocument":{"uri":`)
	write_json_string(&b, path_to_uri(to_view_path(path)))
	fmt.sbprintf(&b, `,"version":%d}},"contentChanges":[{{"text":`, d.version)
	write_json_string(&b, text)
	strings.write_string(&b, `}]}}`)
	send(editor.server_in, strings.to_string(b))
}

@(private = "file")
show_notice :: proc() {
	if editor.notice == "" {
		return
	}
	b := strings.builder_make()
	strings.write_string(&b, `{"jsonrpc":"2.0","method":"window/showMessage","params":{"type":2,"message":`)
	write_json_string(&b, editor.notice)
	strings.write_string(&b, `}}`)
	send(os.stdout, strings.to_string(b))
	delete(editor.notice, editor.heap)
	editor.notice = ""
}

@(private = "file")
open_project :: proc(params: json.Object) {
	start, ok := uri_to_path(json_str(params["rootUri"]))
	if !ok {
		start = json_str(params["rootPath"])
	}
	if folders, has := params["workspaceFolders"].(json.Array); has && start == "" && len(folders) > 0 {
		start, _ = uri_to_path(json_str(object_of(folders[0])["uri"]))
	}
	for dir := strings.trim_right(start, "/"); dir != ""; {
		if os.is_file(join(dir, MANIFEST_FILE)) {
			editor.active = true
			editor.root = strings.clone(dir, editor.heap)
			editor.view = strings.clone(join(dir, ".mead", EDITOR_VIEW, "project"), editor.heap)
			refresh_view()
			return
		}
		parent := os.dir(dir)
		if parent == dir {
			return
		}
		dir = parent
	}
}

// Updates the copy, and the open documents when their names now resolve differently.
@(private = "file")
update_view :: proc() {
	if refresh_view() {
		for path, d in editor.documents {
			text := strings.clone(d.text)
			store_document(path, d.uri, text, d.version)
			send_text(path, d, d.rewritten)
		}
	} else {
		sync_files()
	}
	show_notice()
}

@(private = "file")
handle_client_message :: proc(body: string) -> bool {
	sync.guard(&editor.mutex)
	parsed, err := json.parse_string(body, parse_integers = true)
	message, is_object := parsed.(json.Object)
	if err != nil || !is_object {
		send(editor.server_in, body)
		return true
	}
	method := json_str(message["method"])
	params := object_of(message["params"])
	if method == "initialize" {
		open_project(params)
	}
	if !editor.active {
		send(editor.server_in, body)
		return method != "exit"
	}

	path := document_path(params)
	switch method {
	case "initialized":
		show_notice()
	case "textDocument/didOpen":
		update_view()
		document := object_of(params["textDocument"])
		d := store_document(path, json_str(document["uri"]), json_str(document["text"]), json_int(document["version"]))
		document["text"] = json.String(d.rewritten)
	case "textDocument/didChange":
		changes, _ := params["contentChanges"].(json.Array)
		if d, open := editor.documents[path]; open && len(changes) > 0 {
			// Mead asks editors for full-text changes, so the last one is the whole document.
			text := json_str(object_of(changes[len(changes) - 1])["text"])
			store_document(path, d.uri, text, json_int(object_of(params["textDocument"])["version"]))
			send_text(path, d, d.rewritten)
			return true
		}
	case "textDocument/didSave":
		update_view()
		if d, open := editor.documents[path]; open && json_str(params["text"]) != "" {
			params["text"] = json.String(d.rewritten)
		}
	case "workspace/didChangeWatchedFiles":
		update_view()
	case "textDocument/didClose":
		if d, open := editor.documents[path]; open {
			key, _ := delete_key(&editor.documents, path)
			delete(key, editor.heap)
			delete(d.uri, editor.heap)
			delete(d.text, editor.heap)
			delete(d.rewritten, editor.heap)
			delete(d.edits, editor.heap)
			free(d, editor.heap)
		}
	}

	raw := false
	if id, has_id := message["id"]; has_id && method != "" {
		// The formatter sorts imports by path, so it has to see the bare names.
		raw = strings.has_suffix(method, "ormatting")
		editor.pending[strings.clone(id_key(id), editor.heap)] = {
			method = strings.clone(method, editor.heap),
			path   = strings.clone(path, editor.heap),
			raw    = raw,
		}
	}
	d, open := editor.documents[path]
	if raw && open {
		send_text(path, d, d.text)
	}
	out := message
	if params != nil {
		out["params"] = to_server(params, raw ? nil : edits_of(path))
	} else if result, has_result := message["result"]; has_result {
		out["result"] = to_server(result, nil)
	}
	send_value(editor.server_in, out)
	if raw && open {
		send_text(path, d, d.rewritten)
	}
	return method != "exit"
}

@(private = "file")
position_of :: proc(v: json.Value) -> (o: json.Object, line, character: int, ok: bool) {
	o = v.(json.Object) or_return
	_, has_line := o["line"]
	_, has_character := o["character"]
	return o, int(json_int(o["line"])), int(json_int(o["character"])), has_line && has_character
}

@(private = "file")
map_position :: proc(v: json.Value, edits: []Column_Edit, to_original, is_end: bool) -> bool {
	o, line, character, ok := position_of(v)
	if ok && len(edits) > 0 {
		o["character"] = json.Integer(map_column(edits, line, character, to_original, is_end))
	}
	return ok
}

@(private = "file")
to_server :: proc(v: json.Value, edits: []Column_Edit) -> json.Value {
	#partial switch x in v {
	case json.String:
		if strings.has_prefix(x, "file://") {
			return json.String(server_uri(x))
		}
		// rootPath is a plain path. Everything else that is not a URI is content.
		if x == editor.root {
			return json.String(editor.view)
		}
	case json.Array:
		for &item in x {
			item = to_server(item, edits)
		}
	case json.Object:
		if map_position(x, edits, false, false) {
			return x
		}
		o := x
		for key, &item in o {
			if key == "end" && map_position(item, edits, false, true) {
				continue
			}
			item = to_server(item, edits)
		}
	}
	return v
}

// Messages from OLS

@(private = "file")
handle_server_message :: proc(body: string) -> bool {
	sync.guard(&editor.mutex)
	parsed, err := json.parse_string(body, parse_integers = true)
	message, is_object := parsed.(json.Object)
	if !editor.active || err != nil || !is_object {
		send(os.stdout, body)
		return true
	}
	request: Pending
	if id, has_id := message["id"]; has_id && json_str(message["method"]) == "" {
		if key, value := delete_key(&editor.pending, id_key(id)); key != "" {
			request = {strings.clone(value.method), strings.clone(value.path), value.raw}
			delete(key, editor.heap)
			delete(value.method, editor.heap)
			delete(value.path, editor.heap)
		}
	}
	if request.method == "initialize" {
		request_full_text(object_of(message["result"]))
	}
	if strings.has_prefix(request.method, "textDocument/semanticTokens") {
		map_tokens(object_of(message["result"]), edits_of(request.path))
	}
	for key in ([]string{"params", "result", "error"}) {
		if value, has := message[key]; has {
			message[key] = to_client(value, request.path, request.path, request.raw)
		}
	}
	send_value(os.stdout, message)
	return true
}

// Full-text changes let mead rewrite a document without tracking partial edits.
@(private = "file")
request_full_text :: proc(result: json.Object) {
	capabilities := object_of(result["capabilities"])
	if capabilities == nil {
		return
	}
	#partial switch _ in capabilities["textDocumentSync"] {
	case json.Object:
		sync_options := object_of(capabilities["textDocumentSync"])
		sync_options["change"] = json.Integer(1)
	case:
		capabilities["textDocumentSync"] = json.Integer(1)
	}
}

// Semantic tokens are five integers each, with positions relative to the previous token.
@(private = "file")
map_tokens :: proc(result: json.Object, edits: []Column_Edit) {
	data, ok := result["data"].(json.Array)
	if !ok || len(edits) == 0 {
		return
	}
	line, column, out_line, out_column := 0, 0, 0, 0
	for i := 0; i + 4 < len(data); i += 5 {
		delta_line, delta_column := int(json_int(data[i])), int(json_int(data[i + 1]))
		column = delta_line > 0 ? delta_column : column + delta_column
		line += delta_line
		length := int(json_int(data[i + 2]))
		start := map_column(edits, line, column, true)
		end := map_column(edits, line, column + length, true, true)
		data[i + 1] = json.Integer(line > out_line ? start : max(start - out_column, 0))
		data[i + 2] = json.Integer(max(end - start, 0))
		out_line, out_column = line, start
	}
}

@(private = "file")
to_client :: proc(v: json.Value, path, request_path: string, raw: bool) -> json.Value {
	#partial switch x in v {
	case json.String:
		if strings.has_prefix(x, "file://") {
			return json.String(client_uri(x))
		}
		if strings.contains(x, editor.view) {
			out, _ := strings.replace_all(x, editor.view, editor.root)
			return json.String(out)
		}
	case json.Array:
		for &item in x {
			item = to_client(item, path, request_path, raw)
		}
	case json.Object:
		edits: []Column_Edit
		here := path
		o := x
		// Positions belong to the nearest document that an enclosing object names.
		for uri in ([]string{json_str(o["uri"]), json_str(object_of(o["textDocument"])["uri"])}) {
			if generated, ok := uri_to_path(uri); ok {
				here, _ = rebase(generated, editor.view, editor.root)
			}
		}
		if !raw {
			edits = edits_of(here)
		}
		if map_position(x, edits, true, false) {
			return x
		}
		target := here
		if generated, ok := uri_to_path(json_str(o["targetUri"])); ok {
			target, _ = rebase(generated, editor.view, editor.root)
		}
		if changes, has := o["changes"].(json.Object); has {
			renamed: json.Object
			for uri, item in changes {
				generated, _ := uri_to_path(uri)
				original, _ := rebase(generated, editor.view, editor.root)
				renamed[client_uri(uri)] = to_client(item, original, request_path, raw)
			}
			o["changes"] = renamed
		}
		for key, &item in o {
			switch key {
			case "changes":
				if _, is_edit := item.(json.Object); is_edit {
					continue
				}
			case "end":
				if map_position(item, edits, true, true) {
					continue
				}
			case "newText":
				if !raw {
					item = json.String(restore_imports(here, json_str(item)))
				}
				continue
			case "targetRange", "targetSelectionRange":
				item = to_client(item, target, request_path, raw)
				continue
			case "originSelectionRange":
				item = to_client(item, request_path, request_path, raw)
				continue
			}
			item = to_client(item, here, request_path, raw)
		}
		return o
	}
	return v
}
