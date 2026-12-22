# Mead implementation status

Mead 0.2.0 implements design milestones 1 through 6 and the editor integration on Linux.
It is written in Odin and builds with the stock compiler (tested with `dev-2026-12`).
The [design](design.md) remains the reference for proposed behavior.
This document records what exists, what the first experiments found, and where the implementation differs from the design.

## Implemented

| Milestone | Status | Evidence |
| --- | --- | --- |
| 1. Manifest and discovery | Done | A KDL 2.0.0 reader passes all 338 upstream test cases. Schema validation rejects duplicate properties and selectors. `mead versions` lists GitHub releases across pages, version tags in SemVer order, other tags, branches, and prereleases. |
| 2. Locked source builds | Done | Bare imports build from root and nested packages. Shared types keep one package identity. `#load` assets work. Original and installed sources remain unchanged. A moved branch or tag keeps the locked commit. |
| 3. Source-built tools | Done | Two projects use different tool revisions. A failed build preserves the installed tool and the lockfile. A different compiler binary changes the artifact key. |
| 4. Dependency graphs | Done | A diamond has one revision and one package identity. Conflicts, cycles, and name collisions fail with their routes. Overrides choose a revision or a fork. Tools have separate graphs. |
| 5. Release assets and ranges | Done | Target mismatches, changed bytes, and replaced assets fail. Locked and offline installations send no requests. `1.10.0` is newer than `1.9.0`. Ranges across a graph select one common version. |
| 6. Compiled libraries | Done on Linux | Static and shared libraries with an Odin runtime, a map, and a source dependency build, link, and run beside a program's own runtime. Only declared symbols are visible. |
| Editor integration | Done | Unsaved text is resolved, diagnostics appear in the original files, and navigation opens installed source. Tested with OLS `dev-2026-12`. |

`make test` runs the unit tests, the KDL conformance suite, and these end-to-end scripts:

| Script | Cases | Subject |
| --- | --- | --- |
| `tests/e2e.sh` | 61 | Acceptance cases with local author repositories. |
| `tests/graph.sh` | 47 | Dependency graphs and overrides. |
| `tests/versions.sh` | 25 | Version ranges, alone and across a graph. |
| `tests/assets.sh` | 31 | Release assets from a fake GitHub API. |
| `tests/library.sh` | 29 | Compiled libraries and their contracts. |
| `tests/editor.sh` | 27 | `mead lsp` with a fake server, and with OLS when `MEAD_TEST_OLS` or `PATH` provides it. |
| `tests/release.sh` | 35 | Distribution. |

The release script serves fake GitHub releases from a local server and checks `mead upgrade`, the daily update notice, and `scripts/install.sh` in 35 cases.

Distribution is outside the design milestones.
Pushing a `v*` tag runs `.github/workflows/release.yml`, which publishes Linux amd64 and arm64 binaries, a rendered `install.sh`, and one `SHA256SUMS` as a GitHub release.
`mead upgrade` and `install.sh` verify every download against `SHA256SUMS` and run the new binary before they replace anything.

## Source layout

| Path | Contents |
| --- | --- |
| `kdl/` | The KDL 2.0.0 parser. It keeps every property event in source order, plus byte offsets for manifest edits. |
| `src/manifest.odin` | The `schema 1` reader, validation rules, declaration hash, and comment-preserving insertion. |
| `src/lockfile.odin` | `mead.lock` and `.mead/state.json`. |
| `src/git.odin` | `git ls-remote`, the shared bare-repository cache, and commit export. |
| `src/http.odin` | A minimal libcurl binding and the GitHub releases client. |
| `src/graph.odin` | Recursive resolution, overrides, conflicts, cycles, and name collisions. |
| `src/version.odin` | SemVer, version ranges, and version candidates. |
| `src/install.odin` | Resolution, staging, and atomic publication. |
| `src/artifact.odin` | Isolated tool and library builds, artifact keys, and symbol isolation. |
| `src/asset.odin` | Release assets: platform selection, download, verification, and extraction. |
| `src/editor.odin` | `mead lsp`: the synchronized view and the protocol translation. |
| `src/adapter.odin` | The build copy, import rewriting, and diagnostic mapping. |
| `src/build.odin` | Toolchain discovery and fingerprints, and `build`/`run`. |
| `src/commands.odin` | `init`, `add`, `versions`, `update`, `exec`, `tree`, and `env`. |
| `src/upgrade.odin` | `upgrade` and the daily update notice. |
| `scripts/install.sh` | The install script. `make dist` fills in the release repository. |

## Compiler adapter findings

The design required an Odin experiment before support claims.
These results come from `dev-2026-12`.

- **Unaliased imports take the last path component as their name.**
  `import "widgets"` rewritten to `"../deps/widgets/src"` would bind the name `src`.
  The adapter therefore writes `import widgets "../deps/widgets/src"` when the developer gave no alias.
- **Odin rejects `import` inside `when` blocks.**
  The compiler reports "Cannot use 'import' within a 'when' statement".
  Conditional imports exist only through file suffixes and `#+build` tags.
  The adapter rewrites every `.odin` file and lets the compiler select files for the target.
- **Package identity holds.**
  Every importer of a dependency name resolves to one directory in the build copy.
  A type returned from one project package is assignable in another.
- **Relative assets work.**
  The build copy keeps the project's layout, so `#load("../assets/x.txt")` resolves.
- **Source-location constants expose generated paths.**
  `#file` and `#location()` report `.mead/build/<target>/project/...`.
  Line numbers match the original files.
  Columns differ only on lines whose import literal was rewritten.
- **Diagnostics map back to original files.**
  Mead rewrites `path(line:column)` in compiler output to the original path and shifts columns past a rewritten import.
  The quoted source line under a diagnostic still shows the generated import text.

The adapter tokenizes with `core:odin/tokenizer`.
It changes only the string literal after `import`, and only when the value exactly equals a declared name.
A `foreign import` changes only inside a compiled library's bindings package, where it names the library target.
A dependency name that also names a local package directory beside the importing file is an ambiguity error.

## Behavior details and differences from the design

- **Local `file://` origins are accepted** in addition to HTTPS and SSH.
  They support offline mirrors and the test suite.
- **`rev` requires a full 40- or 64-character commit ID.**
  An abbreviated ID cannot be resolved remotely or locked exactly.
- **`deps` is a reserved dependency name.**
  The build copy has a `deps/` directory at its root, so a dependency named `deps` would always be ambiguous there.
- **A tool's `target` defaults to the tool name.**
  `distribution` defaults to `build`.
- **`mead add` resolves the selection before it edits `meade.kdl`.**
  It inserts the new declaration as text, which leaves comments and formatting unchanged.
  It does not write the lockfile. The next `mead install` resolves and locks the new entry.
- **`mead install` resolves new declarations and reuses locked ones.**
  It stops when a declaration differs from its locked entry and names the `mead update` command to run.
  `--locked` additionally requires the whole declaration hash to match.
- **`mead update` without names re-resolves every selection.**
  A `rev` selection resolves to the same commit.
- **The fetch cache is shallow.**
  Mead fetches the locked commit with `--depth=1`, then falls back to the locked ref.
  A commit that the origin no longer serves fails with its full ID.
- **Submodules are not fetched.** Mead warns when a dependency has `.gitmodules`.

### Dependency graphs

- **A repository is identified by its origin.**
  HTTPS and SSH URLs of one repository are the same dependency.
  Local `file://` origins must match exactly.
- **Selectors conflict only when their commits differ.**
  Two tags on one commit are compatible.
- **Resolution is breadth first.**
  The declaration nearest the project names the directory under `deps/`, so a project can rename a colliding repository by declaring it.
- **Overrides are written in an `overrides` block and name an origin, not an alias.**
  Bare names belong to their authors' scopes, so an alias would be ambiguous.
  An override replaces exact selections, and it must satisfy declared version ranges when its commit has a version tag.
- **Tool graphs use the tool author's overrides.**
  Their sources exist only in the generated build copy, and `mead.lock` records them under the tool.
- **`mead update` accepts transitive names from `mead.lock`.**
  Updating a tool resolves its whole graph again.
- **A dependency without an author manifest uses the project's names**, unless a local package with the same name exists beside the importing file.
  Mead cannot discover what such a dependency needs, so the project must declare it.
- **Lockfile version 2 records the graph.**
  `mead install` upgrades version 1 and keeps its commits. An older mead rejects version 2.

### Version ranges

- **The grammar is a comma-separated list of comparators that must all hold**: `=`, `>`, `>=`, `<`, and `<=`, each with a complete version. A bare version is exact.
- **Mead selects the newest version that satisfies every declared range of a repository.**
  When that choice changes which manifests apply, mead resolves again until the graph is stable.
  It does not backtrack to older versions of other repositories. It reports a conflict instead.
- **An exact selector inside every range wins.**
- **Prereleases need `prereleases=#true`**, or a comparator that names one exactly.
- **Two tags for one version on different commits are an error.**

### Release assets

- **Asset contracts live in the author's `meade.kdl`** as `asset` nodes in an executable target. Mead never guesses from filenames.
- **`mead.lock` records every declared platform**, so one lockfile serves a team on several platforms.
  GitHub does not report a digest for older assets. Mead then records the digest of the first download, and `--locked` refuses an asset without one.
- **Downloads use the asset ID**, which changes when an author replaces the file.
- **Archives with links are rejected**, as are members outside the installation directory.
- `MEAD_GITHUB_API` points mead at a compatible API.

### Compiled libraries

An author adds an `abi` node to a library target. It names a bindings package, the exported symbols, optional `init` and `shutdown` procedures, and who frees returned memory.
A consumer selects the target with `library="<target>"`. Mead builds it from the locked source and links it.

These results come from experiments with `dev-2026-12`:

- **Two Odin runtimes collide in one static link**, because both define the same global symbols.
  Mead links the library into one object and makes everything except the declared symbols local (`ld -r --force-group-allocation`, then `objcopy --keep-global-symbols`).
- **A shared Odin library exports its whole runtime by default.** Mead passes a version script that exports only the declared symbols.
- **A static library's runtime does not start by itself.** Its author must export an `init` procedure that calls `runtime._startup_runtime()`.
- **Odin executables find shared libraries in their own directory**, so mead copies them beside the program.
- Mead checks the result with `nm`. A declared symbol that is missing fails the installation.
- Library sources can use source dependencies, but not other compiled libraries.
- Libraries are always built locally. Prebuilt library assets are not supported.
- The isolation needs GNU binutils, so contracts are limited to Linux.

### Editor integration

`mead lsp` starts OLS on a generated copy in `.mead/editor/project` and translates the protocol.

- Unsaved text is rewritten in memory. Saved files are copied when they change, and the copy is regenerated after an installation.
- Positions on rewritten import lines are mapped in both directions, in UTF-16 units.
- Formatting runs on the original text, because the formatter sorts imports by path.
- An invalid manifest produces a message in the editor. The session continues without dependency names.
- Outside a mead project, messages pass through unchanged.

### Toolchain fingerprint

Tool artifact keys include a digest of the `odin` binary, every file under `base/`, `core/`, and `vendor/`, and `clang --version` (or `ODIN_CLANG_PATH`).
The digest is cached under a key made of those files' sizes and modification times.
The key also includes the target OS and architecture, origin, object format, commit, target name and path, flags, and the tool's locked dependency graph.

## Files mead writes

| Path | Committed | Contents |
| --- | --- | --- |
| `mead.lock` | Yes | JSON with the declaration hash, origins, selectors, refs, object formats, commits, release IDs, overrides, the dependency graph with each author's names, package paths, and author target definitions. |
| `deps/<name>/` | No | The complete tree of the locked commit, without `.git`. |
| `deps/.tools/<name>/source/`, `bin/` | No | Tool source and its built executable. |
| `.mead/state.json` | No | Absolute install paths and tool artifact keys. |
| `deps/.libs/<name>/<target>/` | No | Compiled libraries. |
| `.mead/editor/` | No | The copy that `mead lsp` keeps synchronized. |
| `.mead/build/` | No | Generated build copies. |
| `.mead/bin/` | No | Project build outputs. |
| `$MEAD_CACHE_DIR` | No | Shallow bare repositories, GitHub responses with ETags, release assets by digest, tool and library artifacts, toolchain digests, and `update-check.json`. |

Installation stages into `.mead/tmp/` and publishes with directory renames only after every fetch and build succeeds.
Shared cache entries use `flock` locks and publish through temporary directories.

## Not yet implemented

- Prebuilt library assets, and compiled libraries that depend on other compiled libraries.
- An export command for air-gapped delivery.
- Windows and macOS support. Mead type-checks for both with `odin check`, but neither has been run or validated. On Windows, the package-path containment check does not resolve symlinks.
