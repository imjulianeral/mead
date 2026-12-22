package mead

import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"

/*
Semantic versions and version ranges. SemVer defines ordering but no range
language, so mead defines a small one: comma-separated comparators that must all
hold, such as `>=1.2.0,<2.0.0`. A bare version means exactly that version.
*/

Semver :: struct {
	major, minor, patch: u64,
	pre:                 string,
}

parse_semver :: proc(tag: string) -> (v: Semver, ok: bool) {
	s := strings.trim_prefix(tag, "v")
	if plus := strings.index_byte(s, '+'); plus >= 0 {
		s = s[:plus]
	}
	if dash := strings.index_byte(s, '-'); dash >= 0 {
		v.pre = s[dash + 1:]
		if v.pre == "" {
			return v, false
		}
		s = s[:dash]
	}
	parts := strings.split(s, ".")
	if len(parts) != 3 {
		return v, false
	}
	nums: [3]u64
	for p, i in parts {
		if p == "" || (len(p) > 1 && p[0] == '0') {
			return v, false
		}
		n, nok := strconv.parse_u64_of_base(p, 10)
		if !nok {
			return v, false
		}
		nums[i] = n
	}
	v.major, v.minor, v.patch = nums[0], nums[1], nums[2]
	return v, true
}

semver_less :: proc(a, b: Semver) -> bool {
	if a.major != b.major {return a.major < b.major}
	if a.minor != b.minor {return a.minor < b.minor}
	if a.patch != b.patch {return a.patch < b.patch}
	if a.pre == b.pre {return false}
	if a.pre == "" {return false}
	if b.pre == "" {return true}
	ap := strings.split(a.pre, ".")
	bp := strings.split(b.pre, ".")
	for i in 0 ..< min(len(ap), len(bp)) {
		an, a_num := strconv.parse_u64_of_base(ap[i], 10)
		bn, b_num := strconv.parse_u64_of_base(bp[i], 10)
		switch {
		case a_num && b_num:
			if an != bn {return an < bn}
		case a_num:
			return true
		case b_num:
			return false
		case ap[i] != bp[i]:
			return ap[i] < bp[i]
		}
	}
	return len(ap) < len(bp)
}

Comparison :: enum {
	Equal,
	Greater,
	Greater_Equal,
	Less,
	Less_Equal,
}

Comparator :: struct {
	op:      Comparison,
	version: Semver,
}

parse_version_range :: proc(text: string) -> (range: []Comparator, err: string) {
	out: [dynamic]Comparator
	for part in strings.split(text, ",") {
		s := strings.trim_space(part)
		c: Comparator
		switch {
		case strings.has_prefix(s, ">="): c.op, s = .Greater_Equal, s[2:]
		case strings.has_prefix(s, "<="): c.op, s = .Less_Equal, s[2:]
		case strings.has_prefix(s, ">"):  c.op, s = .Greater, s[1:]
		case strings.has_prefix(s, "<"):  c.op, s = .Less, s[1:]
		case strings.has_prefix(s, "="):  c.op, s = .Equal, s[1:]
		}
		s = strings.trim_space(s)
		ok: bool
		c.version, ok = parse_semver(s)
		if !ok || strings.has_prefix(s, "v") || strings.contains_any(s, " \t+") {
			return nil, fmt.aprintf("%q is not a version comparison; write full versions, such as \">=1.2.0,<2.0.0\" or \"1.2.0\"", strings.trim_space(part))
		}
		append(&out, c)
	}
	return out[:], ""
}

// Prereleases match only when the selection allows them or names one exactly.
range_contains :: proc(range: []Comparator, v: Semver, prerelease, allow_prereleases: bool) -> bool {
	named := false
	for c in range {
		less, greater := semver_less(v, c.version), semver_less(c.version, v)
		holds: bool
		switch c.op {
		case .Equal:         holds = !less && !greater
		case .Greater:       holds = greater
		case .Greater_Equal: holds = !less
		case .Less:          holds = less
		case .Less_Equal:    holds = !greater
		}
		if !holds {
			return false
		}
		named ||= c.op == .Equal
	}
	return !prerelease || allow_prereleases || named
}

Version_Candidate :: struct {
	tag:        string,
	commit:     string,
	version:    Semver,
	prerelease: bool,
	release_id: i64,
}

@(private = "file")
candidate_memo: map[string][]Version_Candidate

// Lists an origin's versions from its Git tags or its GitHub releases, newest first.
version_candidates :: proc(url: string, source: string) -> (candidates: []Version_Candidate, err: string) {
	memo := strings.concatenate({source, "\x00", url})
	if found, ok := candidate_memo[memo]; ok {
		return found, ""
	}
	refs, rerr := git_ls_remote(url)
	if rerr != "" {
		return nil, rerr
	}
	out: [dynamic]Version_Candidate
	for r in refs.refs {
		if !strings.has_prefix(r.name, "refs/tags/") {
			continue
		}
		tag := r.name[len("refs/tags/"):]
		if v, ok := parse_semver(tag); ok {
			append(&out, Version_Candidate{tag, remote_ref_commit(r), v, v.pre != "", 0})
		}
	}
	if source == "releases" {
		gh, is_github := parse_github_url(url)
		if !is_github {
			return nil, "`version-source=\"releases\"` needs a GitHub origin"
		}
		releases, gerr := github_releases(gh)
		if gerr != "" {
			return nil, gerr
		}
		released: [dynamic]Version_Candidate
		for c in out {
			for r in releases {
				if r.tag_name == c.tag && !r.draft {
					append(&released, Version_Candidate{c.tag, c.commit, c.version, c.prerelease || r.prerelease, r.id})
				}
			}
		}
		out = released
	}
	slice.stable_sort_by(out[:], proc(a, b: Version_Candidate) -> bool {return semver_less(b.version, a.version)})
	candidate_memo[memo] = out[:]
	return out[:], ""
}

// The versions of an origin that a selector accepts, newest first.
matching_versions :: proc(url: string, sel: Selector) -> (matches: []Version_Candidate, err: string) {
	range, perr := parse_version_range(sel.value)
	if perr != "" {
		return nil, perr
	}
	candidates, cerr := version_candidates(url, sel.version_source)
	if cerr != "" {
		return nil, cerr
	}
	out: [dynamic]Version_Candidate
	for c in candidates {
		if range_contains(range, c.version, c.prerelease, sel.prereleases) {
			append(&out, c)
		}
	}
	return out[:], ""
}

candidate_source :: proc(url: string, sel: Selector, c: Version_Candidate) -> Locked_Source {
	return {
		git           = url,
		selector      = selector_to_locked(sel),
		ref           = strings.concatenate({"refs/tags/", c.tag}),
		object_format = object_format_for(c.commit),
		commit        = c.commit,
		release_id    = c.release_id,
	}
}

resolve_version :: proc(url: string, sel: Selector) -> (src: Locked_Source, err: string) {
	matches, merr := matching_versions(url, sel)
	if merr != "" {
		return src, merr
	}
	if len(matches) == 0 {
		return src, no_version_message(url, sel)
	}
	if ambiguous := ambiguous_version(matches, 0); ambiguous != "" {
		return src, ambiguous
	}
	return candidate_source(url, sel, matches[0]), ""
}

// Tags such as v1.2.0 and 1.2.0 name one version, so they must name one commit.
ambiguous_version :: proc(matches: []Version_Candidate, index: int) -> string {
	c := matches[index]
	for other in matches {
		if other.commit != c.commit && !semver_less(other.version, c.version) && !semver_less(c.version, other.version) {
			return fmt.aprintf("the tags %q and %q name the same version but different commits; select one with `tag`", c.tag, other.tag)
		}
	}
	return ""
}

@(private = "file")
no_version_message :: proc(url: string, sel: Selector) -> string {
	candidates, _ := version_candidates(url, sel.version_source)
	for c in candidates {
		range, _ := parse_version_range(sel.value)
		if range_contains(range, c.version, c.prerelease, true) {
			return fmt.aprintf("only prereleases of %s match %q, such as %s; allow them with `prereleases=#true`", url, sel.value, c.tag)
		}
	}
	return fmt.aprintf("no version of %s matches %q (see `mead versions %s`)", url, sel.value, url)
}
