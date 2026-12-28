#!/usr/bin/env nu
# update-packages.nu — refresh rev/tag + hashes for everything under packages/
#
# Usage:
#   nu update-packages.nu                      # update every package group under packages/
#   nu update-packages.nu telegram ladybird    # update named groups (dir name, flat file, or any path below packages/)
#   nu update-packages.nu telegram/tg_owt.nix  # update just that file (its group is still used for building)
#   nu update-packages.nu telegram --build     # ... then build until it compiles, auto-fixing missing deps
#   nu update-packages.nu --exclude app2unit   # update all except excluded packages (also reads modules/packages.nix)
#
# Flags:
#   -b, --build            After updating, build the package and loop: parse the build log for missing
#                          dependencies (pkg-config / cmake / headers / commands / -l libs), resolve them to
#                          nixpkgs attributes, add them to buildInputs / nativeBuildInputs (and to the
#                          function arguments), and rebuild — until it succeeds, nothing new can be fixed,
#                          or --max-attempts is hit. Build logs are saved to /tmp/update-packages-<name>.log
#   -n, --no-update        Skip the rev/tag/version bump (still resolves hashes; combine with -b to only
#                          test-build)
#   -m, --max-attempts N   Max iterations for the hash-settling and build/fix loops (default 10)
#   -r, --rehash           Force re-resolution of derived hashes (cargoHash, npmDepsHash, vendorHash, …)
#                          even if no source changed
#   -p, --include-pinned   Also bump sources that are normally left alone: fetchers inside
#                          `overrideAttrs`, and pinned commit shas whose version is not `unstable-*`
#   -e, --exclude LIST     Comma-separated package names to skip, in addition to `exclude` in
#                          modules/packages.nix (explicit positional names still update packages excluded
#                          in modules/packages.nix via callPackage)
#
# Requires: nix (nix-command + flakes), git (or it falls back to `nix run nixpkgs#git`), curl, tar,
# coreutils `sort -V`. Optional: nix-locate (nix-index) gives much better dependency name resolution.
#
# How it works
#   1. Group      Every directory under packages/ is a *group* (telegram/ = default.nix + unwrapped.nix +
#                 tg_owt.nix + …). All .nix files of a group are processed recursively, deepest first.
#   2. Fetchers   Each file is scanned for *every* fetcher block (fetchFromGitHub / Gitea / GitLab /
#                 Codeberg, fetchgit, GitHub fetchurl / fetchzip), not just the first one. Each block is
#                 bumped on its own: owner/repo/domain/url are resolved (also through `repo = pname;`,
#                 `${version}`, `${finalAttrs.version}`), the nearest preceding `version = "…"` is its
#                 scope, and the mode is picked automatically:
#                   tagged    latest stable tag (semver sort, prereleases ignored unless already on one)
#                   unstable  HEAD of the default branch  (version = unstable-<8 sha chars>)
#                 `rev = "v${version}"`, `tag = finalAttrs.version`, literal `rev = "v1.2.3"` etc. are all
#                 handled. A `tag = "v${version}"` in unstable mode becomes `rev = "<sha>"`.
#                 Add `# update-packages: skip` on/above a fetcher to pin it.
#   3. Hashes     Source hashes come from prefetching the archive (or the git checkout when
#                 fetchSubmodules = true). Anything that can't be prefetched faithfully (postFetch, …)
#                 gets a unique placeholder hash.  Derived hashes (cargoHash, npmDepsHash, vendorHash,
#                 pnpmDepsHash, fetchCargoVendor/fetchNpmDeps/… `hash`, versioned fetchpatch) are reset to
#                 unique placeholders when a file changed, and cargoLock.outputHashes is rebuilt from
#                 Cargo.lock.
#   4. Settle     `nix build --dry-run` lists derivations that still need building; only the
#                 fixed-output ones (sources, vendor dirs, …) are built with --keep-going. Every
#                 `specified/got` mismatch is applied to whichever group file contains it. Repeat until
#                 all fixed-output derivations build — nothing is compiled during this phase, and
#                 nested hashes (src -> cargo vendor -> …) resolve in order.

const SRC_RE = '(?<f>fetchFromGitHub|fetchFromGitea|fetchFromGitLab|fetchFromCodeberg|fetchgit|fetchurl|fetchzip)\s*(?:rec\s*)?\{'
const DERIVED_RE = '(?<f>fetchCargoVendor|fetchNpmDeps|fetchPnpmDeps|fetchYarnDeps|fetchDeps|fetchpatch2?|fetchDenoDeps|fetchBunDeps)\s*(?:rec\s*)?\{'
const DERIVED_KEYS = ['cargoHash' 'npmDepsHash' 'vendorHash' 'pnpmDepsHash' 'cargoSha256']

# ───────────────────────────── small helpers ─────────────────────────────

# unique, syntactically valid sha256 SRI placeholder (so `specified:` identifies the field)
def fake-hash [] {
    let n = random int 10000000..99999999 | into string
    let pad = 0..<35 | each {|_| "A" } | str join
    $"sha256-($n)($pad)="
}

def is-fake [h: string] { $h =~ '^sha256-\d{8}A{35}=$' }

def esc-repl [s: string] {
    $s | str replace -a '$' '$$'
}

def count-ch [s: string, c: string] {
    $s | split chars | where {|x| $x == $c } | length
}

def save-lines [file: string, lines: list<string>] {
    (($lines | str join "\n") + "\n") | save -f $file
}

def current-system [] {
    ^nix eval --impure --raw --expr builtins.currentSystem | str trim
}

def extract-field [content: string, key: string] {
    let pattern = ('(?m)^\s*' + $key + '\s*=\s*"(?P<v>[^"]+)"')
    let matches = $content | parse -r $pattern
    if ($matches | is-empty) { null } else { ($matches | first).v }
}

# ───────────────────────────── remote lookups ─────────────────────────────

def --wrapped run-git [...args] {
    with-env {GIT_TERMINAL_PROMPT: "0"} {
        if (which git | is-empty) {
            ^nix run nixpkgs#git -- ...$args | complete
        } else {
            ^git ...$args | complete
        }
    }
}

def remote-tags [url: string] {
    let r = (run-git ls-remote --tags --refs $url)
    if $r.exit_code != 0 { return [] }
    $r.stdout
    | lines
    | each {|l| $l | split row "\t" | get -o 1 | default "" }
    | where {|x| $x | str starts-with "refs/tags/" }
    | each {|x| $x | str replace "refs/tags/" "" }
}

def remote-head [url: string] {
    let r = (run-git ls-remote $url HEAD)
    if $r.exit_code != 0 { return null }
    $r.stdout | lines | get -o 0 | default "" | split row "\t" | first | default null
}

# Highest stable tag whose name is `<prefix><digit>…`. prefix == null means "optional leading v".
def pick-latest-tag [tags: list<string>, prefix, allow_pre: bool] {
    let rx = if $prefix == null { '^v?\d' } else { '^' + ($prefix | str escape-regex) + '\d' }
    let cands = $tags | where {|t| $t =~ $rx }
    let pre_rx = '(?i)(alpha|beta|[-._]?rc[-._]?\d|preview|pre-?release|nightly|snapshot|canary|(^|[-._])dev($|[-._]))'
    let stable = if $allow_pre {
        $cands
    } else {
        $cands | where {|t| not ($t =~ $pre_rx) }
    }
    let pool = if ($stable | is-empty) { $cands } else { $stable }
    if ($pool | is-empty) { return null }
    ($pool | str join "\n") | ^sort -V | lines | last
}

def prefetch-hash [url: string, unpack: bool = true] {
    let r = if $unpack {
        nix store prefetch-file --unpack --hash-type sha256 --json $url | complete
    } else {
        nix store prefetch-file --hash-type sha256 --json $url | complete
    }
    if $r.exit_code != 0 { return null }
    ($r.stdout | from json).hash
}

def prefetch-git-hash [url: string, rev: string, submodules: bool = false] {
    try {
        mut args = ["--url" $url "--rev" $rev "--quiet"]
        if $submodules { $args = ($args | append "--fetch-submodules") }
        let result = if (which nix-prefetch-git | is-empty) {
            ^nix run "nixpkgs#nix-prefetch-git" -- ...$args | complete
        } else {
            ^nix-prefetch-git ...$args | complete
        }
        if $result.exit_code != 0 { return null }
        let base32 = ($result.stdout | from json).sha256
        let sri = nix hash convert --to sri --hash-algo sha256 $base32 | str trim
        if ($sri | is-empty) { null } else { $sri }
    } catch {
        null
    }
}

# ───────────────────────────── nix-source parsing ─────────────────────────────

# value of `key = <expr>;` on a single line within lines[start..end]
def field-in [
    lines: list<string>
    start: int
    end: int
    key: string
] {
    let pat = ('^\s*' + $key + '\s*=\s*(?<v>.+?)\s*;\s*(#.*)?$')
    for i in $start..$end {
        let m = $lines | get $i | parse -r $pat
        if not ($m | is-empty) {
            let raw = $m | first | get v
            let quoted = ($raw =~ '^".*"$')
            return {
                idx: $i
                raw: $raw
                quoted: $quoted
                value: (
                    if $quoted {
                        $raw | str replace -r '^"' '' | str replace -r '"$' ''
                    } else {
                        $raw
                    }
                )
            }
        }
    }
    null
}

# Rewrite line idx as `<indent><key> = "<value>";`, keeping trailing comment.
def set-field [
    lines: list<string>
    idx: int
    key: string
    value: string
] {
    let v = (esc-repl $value)
    $lines | update $idx {|l|
        $l | str replace -r '^(\s*)\w+(\s*=\s*).+?(\s*;\s*(?:#.*)?)$' ('${1}' + $key + '${2}"' + $v + '"${3}')
    }
}

# nearest `key = "value";` at or before `before` (falls back to the first one in the file)
def scope-field [lines: list<string>, before: int, key: string] {
    let pat = ('^\s*' + $key + '\s*=\s*"(?<v>[^"]*)"\s*;')
    let hits = $lines | enumerate | where {|x| $x.item =~ $pat }
    let prior = $hits | where {|x| $x.index < $before }
    let pick = if ($prior | is-empty) {
        $hits | get -o 0
    } else {
        $prior | last
    }
    if $pick == null { null } else {
        {
            idx: $pick.index
            value: (
                $pick.item
                | parse -r $pat
                | first
                | get v
            )
        }
    }
}

def resolve-expr [e: string, vars: record] {
    mut r = $e
    for k in [version pname] {
        let v = $vars | get -o $k
        if $v != null {
            $r = (
                $r
                | str replace -a ('${' + $k + '}') $v
                | str replace -a ('${finalAttrs.' + $k + '}') $v
            )
        }
    }
    $r
}

def attr-value [
    lines: list<string>
    s: int
    e: int
    key: string
    vars: record
    content: string
] {
    let f = (field-in $lines $s $e $key)
    if $f == null { return null }
    if $f.quoted { return (resolve-expr $f.value $vars) }
    let ident = $f.raw | str replace -r '^(finalAttrs|self)\.' ''
    let known = $vars | get -o $ident
    if $known != null { return $known }
    extract-field $content $ident
}

# Find every `<fetcher> {` … `}` block: [{start, end, f}] (line indexes, inclusive)
def find-blocks [lines: list<string>, re: string] {
    let n = $lines | length
    mut out = []
    for i in 0..<$n {
        let m = $lines | get $i | parse -r $re
        if ($m | is-empty) { continue }
        let kw = $m | first | get f
        mut depth = 0
        mut opened = false
        mut endl = -1
        for j in $i..<$n {
            let l = $lines | get $j
            let seg = if $j == $i {
                $l | str replace -r ('^.*?' + $kw) ''
            } else {
                $l
            }
            let o = (count-ch $seg '{')
            let c = (count-ch $seg '}')
            $depth = $depth + $o - $c
            if $o > 0 { $opened = true }
            if $opened and $depth <= 0 {
                $endl = $j
                break
            }
        }
        if $endl >= 0 { $out = ($out | append {start: $i, end: $endl, f: $kw}) }
    }
    $out
}

# bracket depth at the start of every line
def depth-profile [lines: list<string>] {
    mut d = 0
    mut out = []
    for l in $lines {
        $out = ($out | append $d)
        $d = $d + (count-ch $l '{') + (count-ch $l '(') + (count-ch $l '[') - (count-ch $l '}') - (count-ch $l ')') - (count-ch $l ']')
    }
    $out
}

# is line `at` inside an `.overrideAttrs (…)` / `.overrideDerivation (…)` expression?
def in-override [lines: list<string>, depth: list<int>, at: int] {
    let n = $lines | length
    for j in 0..<$at {
        if not ($lines | get $j | str contains "override") { continue }
        if not ($lines | get $j | $in =~ 'override(Attrs|Derivation)') { continue }
        let d = $depth | get $j
        mut stop = $n - 1
        for k in ($j + 1)..<$n {
            if ($depth | get $k) <= $d {
                $stop = $k - 1
                break
            }
        }
        if $at <= $stop { return true }
    }
    false
}

# ───────────────────────────── per-block update ─────────────────────────────

# returns {prefix: string|null, derived: bool}; prefix null = unknown
def ref-affix [raw: string, quoted: bool, version] {
    if not $quoted {
        if $raw =~ '^(finalAttrs\.|self\.)?version$' {
            return {prefix: "", suffix: "", derived: true}
        }
        return {
            prefix: null
            suffix: ""
            derived: true
            unknown: true
        }
    }
    let m = $raw | parse -r '^(?<p>[^$]*)\$\{(?:finalAttrs\.)?version\}(?<s>.*)$'
    if not ($m | is-empty) {
        return {
            prefix: ($m | first).p
            suffix: ($m | first).s
            derived: true
        }
    }
    if $version != null and ($raw | str ends-with $version) {
        return {
            prefix: (
                $raw
                | str substring 0..<(($raw | str length) - ($version | str length))
            )
            suffix: ""
            derived: false
        }
    }
    {prefix: null, suffix: "", derived: false}
}

def block-info [lines: list<string>, b: record, content: string] {
    let s = $b.start
    let e = $b.end
    let ver = (scope-field $lines $s version)
    let pn = (scope-field $lines $s pname)
    let vars = {
        version: ($ver | get -o value)
        pname: ($pn | get -o value)
    }
    {
        s: $s
        e: $e
        ver: $ver
        vars: $vars
    }
}

# Update one fetcher block. Returns {lines, changed, archive_url, note}
def process-block [
    lines: list<string>
    depth: list<int>
    b: record
    content: string
    opts: record
] {
    let s = $b.start
    let e = $b.end
    let none = {lines: $lines, changed: false, archive_url: null}
    let text = $lines | slice $s..$e | str join "\n"

    let marker_from = if $s > 0 { $s - 1 } else { 0 }
    if ($lines | slice $marker_from..$e | str join "\n" | str contains "update-packages: skip") {
        print $"  - ($b.f) @ line ($s + 1): pinned by `update-packages: skip`"
        return $none
    }
    if (not $opts.include_pinned) and (in-override $lines $depth $s) {
        print $"  - ($b.f) @ line ($s + 1): inside overrideAttrs, left alone \(use --include-pinned\)"
        return $none
    }

    let info = (block-info $lines $b $content)
    let vars = $info.vars
    let ver = $info.ver
    let ver_val = $ver | get -o value

    let kind = match $b.f {
        fetchFromGitHub => "github"
        "fetchFromGitea" | "fetchFromCodeberg" => "gitea"
        fetchFromGitLab => "gitlab"
        fetchgit => "git"
        _ => "url"
    }

    # --- locate the repo -------------------------------------------------
    mut owner: any = null
    mut repo: any = null
    mut git_url: any = null
    mut domain: any = null
    mut url_f: any = null
    mut url_prefix: any = null
    if $kind == "url" {
        $url_f = (field-in $lines $s $e "url")
        if $url_f == null {
            print $"  - ($b.f) @ line ($s + 1): no url, skipping"
            return $none
        }
        let m = $url_f.value | parse -r 'github\.com/(?<o>[^/]+)/(?<r>[^/]+)/'
        if ($m | is-empty) {
            print $"  - ($b.f) @ line ($s + 1): not a GitHub URL, skipping"
            return $none
        }
        $owner = ($m | first).o
        $repo = ($m | first).r
        $git_url = $"https://github.com/($owner)/($repo)"
        let pm = (
            $url_f.value
            | parse -r '(?:/download/|/tag/|/archive/refs/tags/|/archive/)(?<p>[^/$]*)\$\{(?:finalAttrs\.)?version\}'
        )
        $url_prefix = if ($pm | is-empty) { null } else { ($pm | first).p }
    } else if $kind == "git" {
        $git_url = (attr-value $lines $s $e "url" $vars $content)
    } else {
        $owner = (attr-value $lines $s $e "owner" $vars $content)
        $repo = (attr-value $lines $s $e "repo" $vars $content)
        if $kind == "gitea" {
            $domain = (attr-value $lines $s $e "domain" $vars $content)
            if $b.f == "fetchFromCodeberg" and $domain == null { $domain = "codeberg.org" }
        } else if $kind == "gitlab" {
            $domain = (
                attr-value $lines $s $e "domain" $vars $content
                | default "gitlab.com"
            )
        }
        if ($owner == null) or ($repo == null) {
            print $"  - ($b.f) @ line ($s + 1): could not resolve owner/repo, skipping"
            return $none
        }
        $git_url = match $kind {
            github => $"https://github.com/($owner)/($repo)"
            _ => (
                if $domain == null { null } else { $"https://($domain)/($owner)/($repo)" }
            )
        }
    }
    if $git_url == null {
        print $"  - ($b.f) @ line ($s + 1): could not determine repository URL, skipping"
        return $none
    }
    let label = $"($b.f) ($git_url)"

    # --- ref handling ----------------------------------------------------
    let hash_f = (
        field-in $lines $s $e "hash"
        | default (field-in $lines $s $e "sha256")
        | default (field-in $lines $s $e "sha512")
    )
    let hash_key = if (field-in $lines $s $e "sha256") != null and (field-in $lines $s $e "hash") == null { "sha256" } else { "hash" }
    if $hash_f == null {
        print $"  - ($label): no hash attribute, skipping"
        return $none
    }

    let ref_key = if $kind == "url" { null } else if (field-in $lines $s $e "tag") != null { "tag" } else if (field-in $lines $s $e "rev") != null { "rev" } else { null }
    if $kind != "url" and $ref_key == null {
        print $"  - ($label): no rev/tag, skipping"
        return $none
    }
    let ref_f = if $ref_key == null { null } else { field-in $lines $s $e $ref_key }
    let ref_resolved = if $ref_f != null and $ref_f.quoted { resolve-expr $ref_f.value $vars } else { null }
    let sha_rx = '^[0-9a-f]{40}$'
    let ref_is_sha = ($ref_resolved != null) and ($ref_resolved =~ $sha_rx)
    let ver_unstable = ($ver_val != null) and ($ver_val | str starts-with "unstable-")
    let ver_is_sha = ($ver_val != null) and ($ver_val =~ $sha_rx)

    let commit_mode = $ver_unstable or ($ref_is_sha and ($ver_val == null or $ver_unstable)) or $ver_is_sha
    if ($ref_is_sha or $ver_is_sha) and (not $ver_unstable) and $ver_val != null and (not $opts.include_pinned) {
        print $"  - ($label): pinned commit with version ($ver_val), left alone \(use --include-pinned\)"
        return $none
    }
    if $kind == "url" and $commit_mode and (not $opts.include_pinned) {
        print $"  - ($label): fetchurl pinned to a commit, left alone \(use --include-pinned\)"
        return $none
    }

    let affix = if $kind == "url" {
        {prefix: $url_prefix, suffix: "", derived: true}
    } else {
        ref-affix $ref_f.value $ref_f.quoted $ver_val
    }

    mut new_ref = ""
    mut new_version: any = null
    if $commit_mode {
        let sha = (remote-head $git_url)
        if $sha == null {
            print $"  ! ($label): could not read default-branch HEAD, skipping"
            return $none
        }
        $new_ref = $sha
        $new_version = $"unstable-(($sha | str substring 0..7))"
        print $"  ($label): latest commit ($sha | str substring 0..7)"
    } else {
        let tags = (remote-tags $git_url)
        let allow_pre = ($ver_val != null) and ($ver_val =~ '(?i)(alpha|beta|rc\d|nightly|preview|snapshot|canary|dev)')
        let tag = (pick-latest-tag $tags $affix.prefix $allow_pre)
        if $tag == null {
            print $"  ! ($label): no suitable tag found, skipping"
            return $none
        }
        $new_ref = $tag
        mut v = $tag
        let pre = $affix.prefix | default ""
        if ($pre | is-not-empty) and ($v | str starts-with $pre) {
            $v = ($v | str substring ($pre | str length)..)
        } else if $affix.prefix == null {
            $v = ($v | str replace -r '^v' '')
        }
        if ($affix.suffix | is-not-empty) and ($v | str ends-with $affix.suffix) {
            $v = (
                $v
                | str substring 0..<(($v | str length) - ($affix.suffix | str length))
            )
        }
        $new_version = $v
        print $"  ($label): latest tag ($tag)"
    }

    # --- archive url / hash ----------------------------------------------
    let vars_new = {
        version: $new_version
        pname: ($vars | get -o pname)
    }
    let archive_url = match $kind {
        github => $"($git_url)/archive/($new_ref).tar.gz"
        gitea => $"($git_url)/archive/($new_ref).tar.gz"
        gitlab => $"($git_url)/-/archive/($new_ref)/($repo)-($new_ref).tar.gz"
        git => null
        _ => (resolve-expr $url_f.value $vars_new)
    }
    let unresolved_url = ($archive_url != null) and ($archive_url | str contains '${')

    let submodules = $text | str contains "fetchSubmodules = true"
    let needs_build_hash = (
        $text =~ '(postFetch|forceFetchGit|fetchLFS|sparseCheckout|deepClone|leaveDotGit|rootDir)'
    )
    let unpack = ($b.f != "fetchurl")

    mut new_hash: any = null
    if $needs_build_hash or $unresolved_url {
        print "  hash needs a build to resolve (postFetch/unresolved URL) — using placeholder"
        $new_hash = (fake-hash)
    } else if $kind == "git" or $submodules {
        print "  hashing the git checkout (submodules / fetchgit) ..."
        $new_hash = (prefetch-git-hash $git_url $new_ref $submodules)
    } else {
        print $"  hashing ($archive_url) ..."
        $new_hash = (prefetch-hash $archive_url $unpack)
    }
    if $new_hash == null {
        print $"  ! ($label): could not prefetch source hash — block left untouched"
        return $none
    }

    # --- write back --------------------------------------------------------
    mut out = $lines
    mut changed = false

    if $new_version != null and $ver != null and $ver.value != $new_version {
        $out = (set-field $out $ver.idx "version" $new_version)
        $changed = true
    }
    # tagged + ref derived from version (`v${version}`, `finalAttrs.version`) -> nothing to write.
    # literal ref, or unstable mode -> write it (unstable renames tag -> rev).
    if $ref_f != null and ($commit_mode or (not $affix.derived)) {
        let key = if $commit_mode { "rev" } else { $ref_key }
        if $ref_f.value != $new_ref or $key != $ref_key {
            $out = (set-field $out $ref_f.idx $key $new_ref)
            $changed = true
        }
    }
    if $kind == "url" and $ver == null {
        print $"  ! ($label): fetchurl without a `version` attribute — cannot bump, skipping"
        return $none
    }
    if $hash_f.value != $new_hash {
        $out = (set-field $out $hash_f.idx $hash_key $new_hash)
        $changed = true
    }
    if $changed { print $"  ✓ updated ($label)" } else { print $"  ✓ ($label) already up to date" }
    {lines: $out, changed: $changed, archive_url: $archive_url}
}

# ───────────────────────────── derived hashes ─────────────────────────────

# Reset every derived hash in `lines` to a unique placeholder. Returns the new lines.
def reset-derived [lines: list<string>] {
    mut out = $lines
    for key in $DERIVED_KEYS {
        let pat = ('^\s*' + $key + '\s*=\s*"sha256-')
        for x in ($out | enumerate | where {|x| $x.item =~ $pat }) {
            $out = (set-field $out $x.index $key (fake-hash))
        }
    }
    for b in (find-blocks $out $DERIVED_RE) {
        let url_f = (field-in $out $b.start $b.end "url")
        # fetchpatch only matters if its url is derived from the version
        if ($b.f | str starts-with "fetchpatch") and ($url_f == null or not ($url_f.raw | str contains '${')) { continue }
        let h = (field-in $out $b.start $b.end "hash")
        if $h != null and $h.quoted {
            $out = (set-field $out $h.idx "hash" (fake-hash))
        }
    }
    $out
}

# ───────────────────────────── Cargo.lock outputHashes ─────────────────────────────

def extract-output-hash-entries [content: string] {
    let lines = $content | lines
    let start = (
        $lines
        | enumerate
        | where {|it| $it.item =~ '^\s*outputHashes\s*=\s*\{' }
        | get -o 0
    )
    if $start == null { return [] }
    let indent = (
        $lines
        | get $start.index
        | parse -r '^(?<i>\s*)outputHashes'
        | first
        | get i
    )
    let close = ('^' + $indent + '\};')
    let end = (
        $lines
        | enumerate
        | skip ($start.index + 1)
        | where {|it| $it.item =~ $close }
        | get -o 0
    )
    if $end == null { return [] }
    let body = (
        $lines
        | skip ($start.index + 1)
        | first ($end.index - $start.index - 1)
        | str join "\n"
    )
    $body | parse -r '"(?<name>[^"]+)"\s*=\s*"(?<hash>[^"]+)";'
}

def replace-output-hashes-block [content: string, entries: list<any>] {
    let lines = $content | lines
    let start = (
        $lines
        | enumerate
        | where {|it| $it.item =~ '^\s*outputHashes\s*=\s*\{' }
        | get -o 0
    )
    if $start == null { return $content }
    let indent = (
        $lines
        | get $start.index
        | parse -r '^(?<i>\s*)outputHashes'
        | first
        | get i
    )
    let close = ('^' + $indent + '\};')
    let end = (
        $lines
        | enumerate
        | skip ($start.index + 1)
        | where {|it| $it.item =~ $close }
        | get -o 0
    )
    if $end == null { return $content }
    let ei = ($indent + "    ")
    let body = $entries | each {|e| $"($ei)\"($e.name)\" = \"($e.hash)\";" }
    let block = [$"($indent)outputHashes = {"] | append $body | append $"($indent)};"
    (
        $lines
        | first $start.index
        | append $block
        | append ($lines | skip ($end.index + 1))
    ) | str join "\n"
}

def parse-git-source [source: string] {
    let parts = $source | str replace -r '^git\+' '' | split row '#'
    if ($parts | length) < 2 { null } else {
        {
            url: (($parts | first) | split row '?' | first)
            rev: ($parts | last)
        }
    }
}

def update-cargo-lock-output-hashes [file: string, archive_url: string] {
    print "  checking cargoLock.outputHashes ..."
    let tmpdir = (mktemp -d)
    let extract = (
        do -i {
            ^curl -fsSL $archive_url | ^tar -xz -C $tmpdir --strip-components=1
        }
        | complete
    )
    let lockfile = $"($tmpdir)/Cargo.lock"
    if $extract.exit_code != 0 or not ($lockfile | path exists) {
        print "  ⚠ no Cargo.lock in source archive, skipping outputHashes"
        rm -rf $tmpdir
        return
    }
    let parsed = (
        try {
            open --raw $lockfile | from toml
        } catch {
            null
        }
    )
    rm -rf $tmpdir
    if $parsed == null {
        print "  ⚠ could not parse Cargo.lock, skipping outputHashes"
        return
    }
    let git_packages = ($parsed.package
        | where {|p| (($p.source? | default "") | str starts-with "git+") }
        | each {|p|
            let parts = (parse-git-source $p.source)
            if $parts == null { null } else { {name: $"($p.name)-($p.version)", url: $parts.url, rev: $parts.rev} }
        }
        | where {|x| $x != null })

    if ($git_packages | is-empty) {
        print "  ✓ no git dependencies in Cargo.lock, clearing outputHashes"
        save-lines $file (replace-output-hashes-block (open --raw $file) [] | lines)
        return
    }
    let unique = (
        $git_packages
        | group-by {|p| $"($p.url)#($p.rev)" }
        | transpose key group
        | each {|g| $g.group | first }
    )
    print $"  found ($git_packages | length) git dep\(s\), ($unique | length) unique repo/rev pair\(s\)"
    mut resolved = {}
    for src in $unique {
        let h = (prefetch-git-hash $src.url $src.rev)
        if $h == null {
            print $"  ⚠ prefetch failed for ($src.url) — placeholder, settled by build"
        } else {
            print $"  ✓ ($src.rev | str substring 0..7): ($h)"
            $resolved = ($resolved | insert $"($src.url)#($src.rev)" $h)
        }
    }
    let snap = $resolved
    let entries = ($git_packages | each {|p|
        {name: $p.name, hash: ($snap | get -o $"($p.url)#($p.rev)" | default (fake-hash))}
    })
    save-lines $file (replace-output-hashes-block (open --raw $file) $entries | lines)
}

# ───────────────────────────── npm lockfile ─────────────────────────────

def refresh-npm-lock [file: string, archive_url: string] {
    let dir = $file | path dirname
    let existing = (
        ["package-lock.json" "npm-shrinkwrap.json"]
        | each {|n| $"($dir)/($n)" }
        | where {|p| $p | path exists }
    )
    let content = (open --raw $file)
    if ($existing | is-empty) and not ($content | str contains "package-lock.json") { return }
    print "  refreshing package-lock.json ..."
    let tmpdir = (mktemp -d)
    let ex = (
        do -i {
            ^curl -fsSL $archive_url | ^tar -xz -C $tmpdir --strip-components=1
        }
        | complete
    )
    if $ex.exit_code != 0 {
        print "  ⚠ could not download source for lockfile"
        rm -rf $tmpdir
        return
    }
    let dest = $"($dir)/package-lock.json"
    let src_lock = (
        ["package-lock.json" "npm-shrinkwrap.json"]
        | each {|n| $"($tmpdir)/($n)" }
        | where {|p| $p | path exists }
        | get -o 0
    )
    if $src_lock != null {
        cp $src_lock $dest
        print "  ✓ lockfile copied from source"
    } else if ($"($tmpdir)/package.json" | path exists) {
        let r = (^npm --prefix $tmpdir install --package-lock-only | complete)
        if $r.exit_code == 0 and ($"($tmpdir)/package-lock.json" | path exists) {
            cp $"($tmpdir)/package-lock.json" $dest
            print "  ✓ lockfile generated with npm"
        } else {
            print $"  ⚠ npm could not generate a lockfile: ($r.stderr | str trim)"
        }
    }
    rm -rf $tmpdir
    # new, untracked files are invisible to flake evaluation in a git tree
    if ($dest | path exists) {
        do -i { ^git add -N $dest } | ignore
    }
}

# ───────────────────────────── file update ─────────────────────────────

def update-file [file: string, opts: record] {
    let content = (open --raw $file)
    mut lines = $content | lines
    let blocks = (find-blocks $lines $SRC_RE)
    mut changed = false
    mut main_url: any = null

    if ($blocks | is-empty) {
        print "  - no fetcher blocks"
    } else {
        let depth = (depth-profile $lines)
        for b in $blocks {
            let r = (process-block $lines $depth $b $content $opts)
            $lines = $r.lines
            if $r.changed { $changed = true }
            if $main_url == null and $r.archive_url != null and (not ($r.archive_url | str contains '${')) {
                $main_url = $r.archive_url
            }
        }
    }

    if $changed or $opts.rehash {
        let reset = (reset-derived $lines)
        if $reset != $lines { print "  derived hashes reset (resolved by the settle phase)" }
        $lines = $reset
    }
    save-lines $file $lines

    if ($changed or $opts.rehash) and $main_url != null {
        let text = (open --raw $file)
        if ($text | str contains "cargoLock") and ($text | str contains "outputHashes") {
            update-cargo-lock-output-hashes $file $main_url
        }
        if ($text | str contains "npmDepsHash") { refresh-npm-lock $file $main_url }
    }
    $changed
}

# ───────────────────────────── groups / targets ─────────────────────────────

def file-sort-key [f: string] {
    let depth = $f | path split | length
    ($depth * -10) + (if ($f | str ends-with "default.nix") { 5 } else { 0 })
}

# Read excluded package directory names from modules/packages.nix.
# Matches Nix semantics: an explicit `exclude = [ ... ];` at the discoverPackages
# call site overrides the default `exclude ? [ ... ]` parameter.
def read-excluded-packages [file: string = "modules/packages.nix"] {
    if not ($file | path exists) { return [] }
    let stripped = (
        open --raw $file
        | lines
        | each {|l| $l | str replace -r '#.*$' '' }
        | str join "\n"
    )
    let explicit = $stripped | parse -r '(?s)\bexclude\s*=\s*\[(?<body>[^\]]*)\]'
    let matched = if not ($explicit | is-empty) {
        $explicit
    } else {
        $stripped | parse -r '(?s)\bexclude\s*\?\s*\[(?<body>[^\]]*)\]'
    }
    if ($matched | is-empty) { return [] }
    $matched
    | each {|m| $m.body | parse -r '"(?<name>[^"]+)"' | each {|r| $r.name } }
    | flatten
    | uniq
}

def parse-exclude-arg [raw: string] {
    $raw
    | split row ","
    | each {|x|
        $x
        | str trim
        | str replace -r '^(\./)?packages/' ''
        | str replace -r '/.*$' ''
        | str replace -r '\.nix$' ''
    }
    | where {|x| $x != "" }
    | uniq
}

# A group is one top-level package: {name, attr, files, all}
def discover-groups [
    names: list<string>
    cli_exclude: list<string> = []
    pkg_exclude: list<string> = []
] {
    let pkg = "packages"
    let top = (
        ls $pkg
        | get name
        | each {|p| $p | path basename }
        | sort
    )
    let all_of = {|g|
        let p = $"($pkg)/($g)"
        if ($p | path type) == "dir" {
            ^find $p -name "*.nix" -type f | lines | sort-by {|f| file-sort-key $f }
        } else {
            [$p]
        }
    }
    let wanted = if ($names | is-empty) {
        $top | each {|t|
            let name = $t | str replace -r '\.nix$' ''
            if ($name in $cli_exclude) {
                print $"==> ($name) — excluded via --exclude, skipping"
                null
            } else if ($name in $pkg_exclude) {
                print $"==> ($name) — excluded in modules/packages.nix, skipping"
                null
            } else {
                {top: $t, only: null}
            }
        } | where {|x| $x != null }
    } else {
        $names | each {|n|
            let rel = $n | str replace -r '^(\./)?packages/' '' | str replace -r '/$' ''
            let first = $rel | split row "/" | first
            let t = if ($top | any {|x| $x == $first }) { $first } else if ($top | any {|x| $x == $"($first).nix" }) { $"($first).nix" } else { null }
            if $t == null {
                print $"==> ($n) — not found under packages/, skipping"
                null
            } else {
                let name = $t | str replace -r '\.nix$' ''
                if ($name in $cli_exclude) {
                    print $"==> ($name) — excluded via --exclude, skipping"
                    null
                } else {
                    let is_sub = $rel | str contains "/"
                    let only = if $is_sub {
                        let cands = [$"packages/($rel)" $"packages/($rel).nix" $"packages/($rel)/default.nix"]
                        $cands | where {|c| $c | path exists } | get -o 0
                    } else { null }
                    {top: $t, only: $only}
                }
            }
        } | where {|x| $x != null }
    }
    $wanted | each {|w|
        let all = (do $all_of $w.top)
        let name = $w.top | str replace -r '\.nix$' ''
        let has_default = $"($pkg)/($w.top)/default.nix" | path exists
        let exposed = $has_default and (not ($name in $pkg_exclude))
        {
            name: $name
            attr: (if $exposed { $w.top } else { null })
            all: $all
            files: (if $w.only != null { [$w.only] } else { $all })
        }
    }
}

def target-expr [file: string] {
    let tpl = 'let
  flake = builtins.getFlake "__ROOT__";
  pkgs = flake.inputs.nixpkgs.legacyPackages.__SYSTEM__;
in
  pkgs.callPackage (import "__FILE__") {}
'
    $tpl | str replace "__ROOT__" (pwd) | str replace "__SYSTEM__" (current-system) | str replace "__FILE__" ($file | path expand)
}

# nix installable args for a group, e.g. [".#telegram"] or ["--impure" "-f" "/tmp/x.nix"]
def target-args [g: record] {
    if $g.attr != null {
        [$".#($g.attr)"]
    } else {
        let defaults = $g.all | where {|f| ($f | path basename) == "default.nix" }
        let entry = if ($defaults | is-empty) { $g.all | first } else { $defaults | last }
        let tmp = (mktemp --suffix .nix)
        target-expr $entry | save -f $tmp
        ["--impure" "-f" $tmp]
    }
}

# ───────────────────────────── settle fixed-output hashes ─────────────────────────────

def parse-mismatches [stderr: string] {
    $stderr | parse -r '(?:specified|wanted):\s*(?<spec>sha256-[A-Za-z0-9+/=]+)\s+got:\s*(?<got>sha256-[A-Za-z0-9+/=]+)' | uniq
}

def list-fods [dry_stderr: string] {
    let drvs = (
        $dry_stderr
        | parse -r '(?m)^\s+(?<d>/\S+\.drv)\s*$'
        | get d
        | uniq
    )
    if ($drvs | is-empty) { return [] }
    let r = (^nix derivation show ...$drvs | complete)
    if $r.exit_code != 0 { return [] }
    let j = $r.stdout | from json
    let ds = $j | get -o derivations | default $j
    $ds
    | transpose path d
    | where {|x|
        let o = $x.d.outputs? | default {} | get -o out
        ($o != null) and ((($o | get -o hash) != null) or (($o | get -o hashAlgo) != null))
    }
    | get path
    | each {|p| if ($p | str starts-with "/") { $p } else { $"/nix/store/($p)" } }
}

# apply "specified -> got" replacements to whichever group file holds the old hash
def apply-mismatches [g: record, ms: list<any>] {
    mut applied = 0
    for m in $ms {
        mut hit = false
        for f in $g.all {
            let text = (open --raw $f)
            if ($text | str contains $m.spec) {
                $"(($text | str replace -a $m.spec $m.got))" | save -f $f
                print $"  ✓ ($f): ($m.got)"
                $hit = true
                $applied = $applied + 1
            }
        }
        if not $hit { print $"  ⚠ ($m.spec) not found in any group file — hash lives outside packages/" }
    }
    $applied
}

# add a placeholder entry when eval says `No hash was found while vendoring the git dependency X`
def fix-missing-output-hash [g: record, stderr: string] {
    let m = (
        $stderr
        | parse -r 'No hash was found while vendoring the git dependency (?<k>[^\s.]+(?:-[^\s.]+)*[^\s]*)'
    )
    if ($m | is-empty) { return false }
    let key = (
        $m
        | first
        | get k
        | str replace -r '[.,;:]$' ''
    )
    for f in $g.all {
        let text = (open --raw $f)
        if $text =~ '(?m)^\s*outputHashes\s*=\s*\{' {
            let entries = extract-output-hash-entries $text | append {name: $key, hash: (fake-hash)}
            save-lines $f (replace-output-hashes-block $text $entries | lines)
            print $"  ⚠ outputHashes was missing ($key) — placeholder added to ($f)"
            return true
        }
    }
    false
}

def settle-fods [g: record, opts: record] {
    print "  settling fixed-output hashes ..."
    for i in 1..$opts.max_attempts {
        let t = (target-args $g)
        let dry = (^nix build ...$t --dry-run --no-link | complete)
        if $dry.exit_code != 0 {
            if (fix-missing-output-hash $g $dry.stderr) { continue }
            print "  ⚠ evaluation failed, cannot settle hashes:"
            $dry.stderr | lines | last 15 | each {|l| print $"    ($l)" }
            return false
        }
        let fods = (list-fods $dry.stderr)
        if ($fods | is-empty) {
            print "  ✓ all fixed-output derivations are available"
            return true
        }
        print $"  attempt ($i): building ($fods | length) fixed-output derivation\(s\) ..."
        let r = (
            ^nix build --no-link --keep-going ...($fods | each {|d| $"($d)^out" })
            | complete
        )
        if $r.exit_code == 0 { continue }
        let ms = (parse-mismatches $r.stderr)
        if ($ms | is-empty) {
            print "  ⚠ fixed-output build failed without a hash mismatch (network / 404 / bad URL?):"
            $r.stderr | lines | last 15 | each {|l| print $"    ($l)" }
            return false
        }
        if (apply-mismatches $g $ms) == 0 { return false }
    }
    print "  ⚠ gave up settling hashes (max attempts)"
    false
}

# ───────────────────────────── build + missing-dependency fixer ─────────────────────────────

def existing-attrs [attrs: list<string>] {
    if ($attrs | is-empty) { return [] }
    let list = $attrs | each {|a| '"' + $a + '"' } | str join " "
    let expr = (
        'let flake = builtins.getFlake "' + (pwd) + '"; pkgs = flake.inputs.nixpkgs.legacyPackages.' + (current-system) + '; in map (a: (builtins.tryEval (let v = pkgs.lib.attrByPath (pkgs.lib.splitString "." a) null pkgs; in v != null && pkgs.lib.isDerivation v)).value) [ ' + $list + ' ]'
    )
    let r = (^nix eval --json --impure --expr $expr | complete)
    if $r.exit_code != 0 { return [] }
    let flags = $r.stdout | from json
    $attrs | zip $flags | where {|p| $p.1 } | each {|p| $p.0 }
}

def locate-attrs [path: string] {
    if (which nix-locate | is-empty) { return [] }
    let r = (^nix-locate --minimal --top-level --at-root $path | complete)
    if $r.exit_code != 0 { return [] }
    $r.stdout | lines | each {|l| $l | str replace -r '\.(out|dev|bin|lib|man|doc|info|static|debug)$' '' } | uniq | first 8
}

def name-variants [name: string] {
    let l = $name | str lowercase | str replace -r '\s.*$' ''
    let dashed = $l | str replace -a '_' '-'
    let no_ver = $l | str replace -r '[-_]?\+?-?\d+(\.\d+)*$' ''
    let joined = $l | str replace -r '\+?-(\d+)(\.\d+)*$' '${1}'
    let gtk = $l | str replace -r '\+-(\d+)(\.\d+)*$' '${1}'
    let base = [$l $dashed $joined $gtk $no_ver] | where {|x| $x | is-not-empty }
    let libs = (
        $base
        | each {|x| if ($x | str starts-with "lib") { $x | str replace -r '^lib' '' } else { $"lib($x)" } }
    )
    $base | append $libs | uniq
}

def candidate-attrs [kind: string, name: string] {
    mut c = []
    match $kind {
        "pkgconfig" => { $c = (locate-attrs $"/lib/pkgconfig/($name).pc") }
        "header" => { $c = (locate-attrs $"/include/($name)") }
        "command" => { $c = (locate-attrs $"/bin/($name)") }
        "lib" => { $c = (locate-attrs $"/lib/lib($name).so") }
        _ => { }
    }
    mut extra = (name-variants $name)
    if $kind == "header" {
        let stem = $name | path basename | str replace -r '\.[^.]+$' ''
        let dir = $name | path dirname
        $extra = ($extra | append (name-variants $stem))
        if $dir != "" and $dir != "." { $extra = ($extra | append (name-variants $dir)) }
    }
    if $kind == "command" { $extra = [$name] | append $extra }
    if $kind == "cmake" {
        let qt = $name | parse -r '^Qt6(?<m>\w+)$'
        if not ($qt | is-empty) {
            let m = (
                $qt
                | first
                | get m
                | str lowercase
            )
            $extra = ([$"qt6Packages.qt($m)" $"kdePackages.qt($m)"] | append $extra)
        }
    }
    let all = $c | append $extra | uniq
    let ok = (existing-attrs $all)
    $all | where {|a| $ok | any {|o| $o == $a } }
}

# regex -> kind, run over the failing derivation's log
def detect-missing [log: string] {
    let rules = [
        {
            kind: "pkgconfig"
            re: "Package '(?<n>[^']+)'(?:, required by '[^']*')?,? not found"
        }
        {
            kind: "pkgconfig"
            re: 'Package (?<n>[A-Za-z0-9_.+-]+) was not found in the pkg-config search path'
        }
        {kind: "pkgconfig", re: "No package '(?<n>[^']+)' found"}
        {kind: "pkgconfig", re: 'Dependency "(?<n>[^"]+)" not found'}
        {kind: "pkgconfig", re: 'Run-time dependency (?<n>\S+) found: NO'}
        {
            kind: "pkgconfig"
            re: 'The system library `(?<n>[^`]+)` required by crate'
        }
        {
            kind: "cmake"
            re: 'Could not find a package configuration file provided by "(?<n>[^"]+)"'
        }
        {
            kind: "header"
            re: 'fatal error: (?<n>[\w./+\-]+): No such file or directory'
        }
        {
            kind: "header"
            re: "'(?<n>[\\w./+\\-]+\\.h(?:pp|xx)?)' file not found"
        }
        {kind: "command", re: 'line \d+: (?<n>[\w.+\-]+): command not found'}
        {kind: "command", re: '(?m)^(?<n>[\w.+\-]+): command not found'}
        {kind: "command", re: "Program '(?<n>[^']+)' not found"}
        {
            kind: "command"
            re: "exec: \"(?<n>[^\"]+)\": executable file not found"
        }
        {kind: "lib", re: 'cannot find -l(?<n>[\w.+\-]+)'}
    ]
    mut found = []
    for r in $rules {
        for m in ($log | parse -r $r.re) {
            $found = ($found | append {kind: $r.kind, name: ($m.n | str trim)})
        }
    }
    if ($log | str contains "CMake Error") {
        for m in ($log | parse -r 'Could NOT find (?<n>\w+)') {
            $found = ($found | append {kind: "cmake", name: $m.n})
        }
    }
    $found | uniq
}

# add `attr` to the function formals and to (native)buildInputs
def add-dependency [file: string, attr: string, native: bool] {
    let arg = $attr | split row "." | first
    mut lines = open --raw $file | lines
    let hdr = (
        $lines
        | enumerate
        | where {|x| $x.item =~ '^\}(\s*@\s*\w+)?\s*:' }
        | get -o 0
    )
    if $hdr == null or not (($lines | first) =~ '^\{\s*$') {
        return {ok: false, msg: "function header is not in multi-line `{ … }:` form"}
    }
    let formals = $lines | slice 0..<$hdr.index
    if not ($formals | any {|l| $l =~ ('^\s*' + $arg + '\s*(,|\?|$)') }) {
        mut pos = $hdr.index
        let prev = $lines | get ($pos - 1)
        if ($prev | str trim) == "..." { $pos = $pos - 1 }
        let before = $lines | get ($pos - 1)
        let indent = (
            $before
            | parse -r '^(?<i>\s*)'
            | first
            | get i
        )
        if not ($before | str trim | str ends-with ",") and ($before | str trim) != "{" {
            $lines = ($lines | update ($pos - 1) {|l| $l + "," })
        }
        $lines = ($lines | insert $pos $"($indent)($arg),")
    }
    let key = if $native { "nativeBuildInputs" } else { "buildInputs" }
    let kpat = ('^\s*' + $key + '\s*=\s*\[')
    let at = (
        $lines
        | enumerate
        | where {|x| $x.item =~ $kpat }
        | get -o 0
    )
    if $at == null {
        return {
            ok: false
            msg: $"no `($key) = [` list found"
        }
    }
    let line = $at.item
    if ($line | str contains "]") {
        $lines = (
            $lines
            | update $at.index {|l| $l | str replace '[' $"[($attr) " | str replace -r '\[(\S+) \s*\]' '[${1}]' }
        )
    } else {
        mut k = $at.index + 1
        while $k < ($lines | length) and not (($lines | get $k) =~ '^\s*\]') {
            if (($lines | get $k) | str trim | str replace -r '\s*#.*$' '') == $attr {
                return {
                    ok: false
                    msg: $"($attr) is already in ($key)"
                }
            }
            $k = $k + 1
        }
        let ind = (
            $line
            | parse -r '^(?<i>\s*)'
            | first
            | get i
        )
        $lines = ($lines | insert ($at.index + 1) $"($ind)    ($attr)")
    }
    save-lines $file $lines
    {
        ok: true
        msg: $"($attr) -> ($key)"
    }
}

# which group file defines the derivation named `drvname-<version>`?
def file-for-drv [g: record, drvname: string] {
    let hits = ($g.all | each {|f|
        let pn = (extract-field (open --raw $f) "pname")
        {f: $f, pn: $pn}
    } | where {|x| $x.pn != null and (($drvname == $x.pn) or ($drvname | str starts-with $"($x.pn)-")) })
    if ($hits | is-empty) {
        null
    } else {
        $hits | sort-by {|x| $x.pn | str length } | last | get f
    }
}

def build-and-fix [g: record, opts: record] {
    print "  building (this can take a while) ..."
    mut tried = []
    let logfile = $"/tmp/update-packages-($g.name).log"
    for i in 1..$opts.max_attempts {
        let t = (target-args $g)
        let r = (^nix build ...$t --no-link --keep-going -L | complete)
        $"($r.stderr)" | save -f $logfile
        if $r.exit_code == 0 {
            print $"  ✓ ($g.name) builds successfully"
            return true
        }
        let ms = (parse-mismatches $r.stderr)
        if not ($ms | is-empty) {
            print "  hash mismatch during build:"
            if (apply-mismatches $g $ms) > 0 { continue }
        }
        # find the failing derivation(s)
        let failed = (
            $r.stderr
            | parse -r "builder for '/nix/store/[^-]+-(?<n>[^']+)\\.drv' failed"
            | get n
            | uniq
        )
        mut fixed_any = false
        let names = if ($failed | is-empty) { [""] } else { $failed }
        for dn in $names {
            let seg = if $dn == "" { $r.stderr } else {
                let pfx = ($dn + "> ")
                let s = (
                    $r.stderr
                    | lines
                    | where {|l| $l | str contains $pfx }
                    | each {|l| $l | split row $pfx | skip 1 | str join $pfx }
                )
                if ($s | is-empty) {
                    $r.stderr
                } else {
                    $s | str join "\n"
                }
            }
            let target_file = if $dn == "" { null } else { file-for-drv $g $dn }
            let file = (
                $target_file
                | default (
                    $g.all
                    | where {|f| $f | str ends-with "default.nix" }
                    | get -o 0
                )
                | default ($g.all | first)
            )
            for m in (detect-missing $seg) {
                let key = $"($file):($m.kind):($m.name)"
                if ($tried | any {|k| $k == $key }) { continue }
                $tried = ($tried | append $key)
                let cands = (candidate-attrs $m.kind $m.name)
                if ($cands | is-empty) {
                    print $"  ⚠ missing ($m.kind) `($m.name)` — no nixpkgs attribute found, add it manually"
                    continue
                }
                let attr = $cands | first
                let res = ((add-dependency
                    $file
                    $attr
                    ($m.kind == "command")
                ))
                if $res.ok {
                    print $"  + ($m.kind) `($m.name)` => ($res.msg) in ($file)"
                    $fixed_any = true
                } else {
                    print $"  ⚠ could not add ($attr) for ($m.kind) `($m.name)` to ($file): ($res.msg)"
                }
            }
        }
        if not $fixed_any {
            print $"  ✗ build failed and no further missing dependency could be fixed automatically \(log: ($logfile)\):"
            $r.stderr | lines | last 25 | each {|l| print $"    ($l)" }
            return false
        }
        print $"  retrying build \(attempt ($i + 1) of ($opts.max_attempts)\) ..."
    }
    print $"  ✗ gave up after ($opts.max_attempts) attempts \(log: ($logfile)\)"
    false
}

# ───────────────────────────── entry point ─────────────────────────────

def main [
    ...names: string
    --build (-b)                 # build after updating; auto-add missing dependencies until it compiles
    --no-update (-n)             # skip rev/tag/version bump
    --max-attempts (-m): int = 10
    --rehash (-r)                # force re-resolving derived hashes
    --include-pinned (-p)        # also bump overrideAttrs fetchers / pinned commits
    --exclude (-e): string = ""  # comma-separated packages to exclude (in addition to modules/packages.nix)
] {
    let opts = {
        max_attempts: $max_attempts
        rehash: $rehash
        include_pinned: $include_pinned
    }
    let pkg_exclude = (read-excluded-packages)
    let cli_exclude = (parse-exclude-arg $exclude)
    let groups = (discover-groups $names $cli_exclude $pkg_exclude)
    mut failures = []
    for g in $groups {
        print $"==> ($g.name)"
        if not $no_update or $rehash {
            for f in $g.files {
                print $"--> ($f)"
                try {
                    if $no_update {
                        # only the derived-hash reset
                        save-lines $f (reset-derived (open --raw $f | lines))
                    } else {
                        update-file $f $opts | ignore
                    }
                } catch {|err|
                    print -e $"  ! failed: ($err.msg)"
                }
            }
        }
        let ok = (
            try {
                settle-fods $g $opts
            } catch {|err|
                print -e $"  ! settle failed: ($err.msg)"
                false
            }
        )
        if $build {
            let built = (
                try {
                    build-and-fix $g $opts
                } catch {|err|
                    print -e $"  ! build failed: ($err.msg)"
                    false
                }
            )
            if not $built { $failures = ($failures | append $g.name) }
        } else if not $ok {
            $failures = ($failures | append $g.name)
        }
    }
    if not ($failures | is-empty) {
        print -e $"\nneeds attention: ($failures | str join ', ')"
        exit 1
    }
}
