#!/usr/bin/env bash
#
# bump.sh — the Nimbox ship command.
#
# Single source of truth: the repo-root `VERSION` file. A `version.json`
# manifest declares where that value must be stamped (the "targets") and which
# branch releases ship from. The main command performs the whole guarded
# release: bump VERSION, stamp every target, commit, tag, and push exactly
# that commit and tag atomically. CI (the reusable release workflows) runs
# `verify` against the pushed tag before publishing.
#
# usage: bump <major|minor|patch|X.Y.Z>   guarded release (see below)
#        bump current                     print the version (from VERSION)
#        bump apply                       stamp VERSION into every target
#        bump verify [<tag>]              assert targets (and tag) == VERSION
#
# The release pipeline:
#   1. guards — on the release branch; working tree clean; after a fetch,
#      the local branch exactly matches its origin counterpart
#   2. release commit — bump VERSION, stamp targets, commit "Release x.y.z"
#   3. tag + atomic push — tag vx.y.z, then push branch and tag together
#      (--atomic): both land or neither does; the guards prove nothing else
#      can be pushed
#
# Deps: git, jq, perl (all stable, ubiquitous). No language runtime.
#
# Canonical copy — lives in nimbox/build-tools. Consumer repos fetch this via a
# thin `scripts/bump` bootstrap and carry only their own VERSION and
# version.json.

set -euo pipefail

# --- locate repo root (where VERSION + version.json live) --------------------

ROOT="$(git rev-parse --show-toplevel)"
cd "$ROOT"

VERSION_FILE="VERSION"
MANIFEST="version.json"

SEMVER_RE='^[0-9]+\.[0-9]+\.[0-9]+$'

die() { echo "error: $*" >&2; exit 1; }

require() {
    command -v "$1" >/dev/null 2>&1 || die "missing required tool: $1"
}

require git
require jq
require perl

[ -f "$VERSION_FILE" ] || die "no $VERSION_FILE at repo root ($ROOT)"
[ -f "$MANIFEST" ]     || die "no $MANIFEST at repo root ($ROOT)"

# --- truth + manifest accessors ----------------------------------------------

read_version() {
    tr -d '[:space:]' < "$VERSION_FILE"
}

tag_prefix() {
    jq -r '.tagPrefix // "v"' "$MANIFEST"
}

release_branch() {
    jq -r '.branch // "main"' "$MANIFEST"
}

target_count() {
    jq '.targets | length' "$MANIFEST"
}

# Render a target's value from the version and its optional template.
render() {
    # $1 = version, $2 = template ("{version}" default)
    local version="$1" template="$2"
    printf '%s' "${template//\{version\}/$version}"
}

# --- per-type write (apply) --------------------------------------------------

apply_json() {
    # $1 = file, $2 = jq path expr, $3 = value
    local file="$1" path="$2" value="$3" tmp
    [ -f "$file" ] || die "target file not found: $file"
    tmp="$(mktemp)"
    jq --indent 2 --arg v "$value" "$path = \$v" "$file" > "$tmp"
    mv "$tmp" "$file"
}

apply_properties() {
    # $1 = file, $2 = key, $3 = value
    local file="$1" key="$2" value="$3"
    [ -f "$file" ] || die "target file not found: $file"
    if grep -q "^${key}=" "$file"; then
        KEY="$key" VAL="$value" perl -i -pe 's/^\Q$ENV{KEY}\E=.*$/$ENV{KEY}=$ENV{VAL}/' "$file"
    else
        printf '%s=%s\n' "$key" "$value" >> "$file"
    fi
}

apply_regex() {
    # $1 = file, $2 = pattern (one capture group around the version), $3 = value
    local file="$1" pattern="$2" value="$3"
    [ -f "$file" ] || die "target file not found: $file"
    PAT="$pattern" VAL="$value" perl -i -pe 'if (/$ENV{PAT}/) { my $c = $1; s/\Q$c\E/$ENV{VAL}/ }' "$file"
}

# --- per-type read (verify) --------------------------------------------------

read_json() {
    jq -r "$2" "$1"
}

read_properties() {
    # $1 = file, $2 = key
    grep "^${2}=" "$1" | head -1 | sed "s/^${2}=//"
}

read_regex() {
    # $1 = file, $2 = pattern
    PAT="$2" perl -ne 'if (/$ENV{PAT}/) { print $1; exit }' "$1"
}

# --- npm targets -------------------------------------------------------------

# npm owns package.json and package-lock.json; stamping them out-of-band would
# couple this script to npm's serialization. Apply therefore delegates to
# `npm version`, which writes both files natively; verify only reads.

apply_npm() {
    # $1 = directory, $2 = value, $3 = target json
    local directory="$1" value="$2" workspaces
    require npm
    workspaces="$(jq -r '.workspaces // false' <<<"$3")"
    [ -f "$directory/package.json" ] || die "target package.json not found in: $directory"
    if [ "$workspaces" = "true" ]; then
        (cd "$directory" && npm version "$value" --no-git-tag-version --allow-same-version \
            --workspaces --include-workspace-root >/dev/null)
    else
        (cd "$directory" && npm version "$value" --no-git-tag-version --allow-same-version >/dev/null)
    fi
}

verify_npm() {
    # $1 = directory, $2 = expected
    local directory="$1" expected="$2" actual
    if [ ! -f "$directory/package.json" ]; then
        echo "DRIFT  $directory/package.json: file not found" >&2
        VERIFY_FAILURES=$((VERIFY_FAILURES + 1))
        return
    fi
    actual="$(read_json "$directory/package.json" '.version')"
    if [ "$actual" != "$expected" ]; then
        echo "DRIFT  $directory/package.json (.version): expected \"$expected\", found \"$actual\"" >&2
        VERIFY_FAILURES=$((VERIFY_FAILURES + 1))
    fi
    if [ -f "$directory/package-lock.json" ]; then
        local lock_path
        for lock_path in '.version' '.packages[""].version'; do
            actual="$(read_json "$directory/package-lock.json" "$lock_path")"
            if [ "$actual" != "$expected" ]; then
                echo "DRIFT  $directory/package-lock.json ($lock_path): expected \"$expected\", found \"$actual\"" >&2
                VERIFY_FAILURES=$((VERIFY_FAILURES + 1))
            fi
        done
    fi
}

# --- pnpm targets ------------------------------------------------------------

# A pnpm project refuses npm through devEngines, so its package.json is stamped
# by `pnpm version`. The pnpm lock records no version of the project itself, so
# verify reads package.json alone.

apply_pnpm() {
    # $1 = directory, $2 = value
    local directory="$1" value="$2"
    require pnpm
    [ -f "$directory/package.json" ] || die "target package.json not found in: $directory"
    (cd "$directory" && pnpm version "$value" --no-git-tag-version --no-git-checks --allow-same-version >/dev/null)
}

verify_pnpm() {
    # $1 = directory, $2 = expected
    local directory="$1" expected="$2" actual
    if [ ! -f "$directory/package.json" ]; then
        echo "DRIFT  $directory/package.json: file not found" >&2
        VERIFY_FAILURES=$((VERIFY_FAILURES + 1))
        return
    fi
    actual="$(read_json "$directory/package.json" '.version')"
    if [ "$actual" != "$expected" ]; then
        echo "DRIFT  $directory/package.json (.version): expected \"$expected\", found \"$actual\"" >&2
        VERIFY_FAILURES=$((VERIFY_FAILURES + 1))
    fi
}

# --- iterate targets ---------------------------------------------------------

# Calls a function name ($1) for each target with:
#   <type> <file> <locator> <value> <target json>
# where <locator> is `path` (json), `key` (properties), `pattern` (regex),
# or `directory` (npm, pnpm).
for_each_target() {
    local fn="$1" version count i t type file template value locator
    version="$(read_version)"
    count="$(target_count)"
    for (( i = 0; i < count; i++ )); do
        t="$(jq -c ".targets[$i]" "$MANIFEST")"
        type="$(jq -r '.type' <<<"$t")"
        file="$(jq -r '.file // empty' <<<"$t")"
        template="$(jq -r '.template // "{version}"' <<<"$t")"
        value="$(render "$version" "$template")"
        case "$type" in
            json)       locator="$(jq -r '.path' <<<"$t")" ;;
            properties) locator="$(jq -r '.key' <<<"$t")" ;;
            regex)      locator="$(jq -r '.pattern' <<<"$t")" ;;
            npm)        locator="$(jq -r '.directory // "."' <<<"$t")" ;;
            pnpm)       locator="$(jq -r '.directory // "."' <<<"$t")" ;;
            *)          die "unknown target type \"$type\" in $MANIFEST" ;;
        esac
        "$fn" "$type" "$file" "$locator" "$value" "$t"
    done
}

_apply_one() {
    case "$1" in
        json)       apply_json "$2" "$3" "$4" ;;
        properties) apply_properties "$2" "$3" "$4" ;;
        regex)      apply_regex "$2" "$3" "$4" ;;
        npm)        apply_npm "$3" "$4" "$5" ;;
        pnpm)       apply_pnpm "$3" "$4" ;;
    esac
}

VERIFY_FAILURES=0
_verify_one() {
    local type="$1" file="$2" locator="$3" expected="$4" actual
    if [ "$type" = "npm" ]; then
        verify_npm "$locator" "$expected"
        return
    fi
    if [ "$type" = "pnpm" ]; then
        verify_pnpm "$locator" "$expected"
        return
    fi
    [ -f "$file" ] || { echo "DRIFT  $file: file not found" >&2; VERIFY_FAILURES=$((VERIFY_FAILURES + 1)); return; }
    case "$type" in
        json)       actual="$(read_json "$file" "$locator")" ;;
        properties) actual="$(read_properties "$file" "$locator")" ;;
        regex)      actual="$(read_regex "$file" "$locator")" ;;
    esac
    if [ "$actual" != "$expected" ]; then
        echo "DRIFT  $file ($locator): expected \"$expected\", found \"$actual\"" >&2
        VERIFY_FAILURES=$((VERIFY_FAILURES + 1))
    fi
}

# --- subcommands -------------------------------------------------------------

cmd_current() {
    read_version
    echo
}

cmd_apply() {
    for_each_target _apply_one
    echo "applied $(read_version) to $(target_count) target(s)"
}

cmd_verify() {
    local tag="${1:-}" version
    version="$(read_version)"
    [[ "$version" =~ $SEMVER_RE ]] || die "$VERSION_FILE is not a semver: \"$version\""
    VERIFY_FAILURES=0
    for_each_target _verify_one
    if [ -n "$tag" ]; then
        local expected_tag="$(tag_prefix)${version}"
        if [ "$tag" != "$expected_tag" ]; then
            echo "DRIFT  tag \"$tag\" != \"$expected_tag\" (from $VERSION_FILE)" >&2
            VERIFY_FAILURES=$((VERIFY_FAILURES + 1))
        fi
    fi
    if [ "$VERIFY_FAILURES" -ne 0 ]; then
        die "$VERIFY_FAILURES version mismatch(es)"
    fi
    echo "ok: $version consistent across $(target_count) target(s)${tag:+ and tag $tag}"
}

cmd_release() {
    local part="$1"
    local branch current_branch
    branch="$(release_branch)"

    # 1. guards
    current_branch="$(git branch --show-current)"
    [ "$current_branch" = "$branch" ] || die "not on $branch (on \"${current_branch:-detached HEAD}\")"
    [ -z "$(git status --porcelain)" ] || die "working tree not clean; commit or stash first"
    git fetch --quiet origin "$branch" || die "could not fetch origin/$branch"
    [ "$(git rev-parse HEAD)" = "$(git rev-parse "origin/$branch")" ] \
        || die "local $branch does not match origin/$branch; sync first (git pull / git push your work through review)"

    # 2. release commit
    local version major minor patch new_version
    version="$(read_version)"
    case "$part" in
        major|minor|patch)
            [[ "$version" =~ $SEMVER_RE ]] || die "$VERSION_FILE is not a semver: \"$version\""
            IFS='.' read -r major minor patch <<<"$version"
            case "$part" in
                major) major=$((major + 1)); minor=0; patch=0 ;;
                minor) minor=$((minor + 1)); patch=0 ;;
                patch) patch=$((patch + 1)) ;;
            esac
            new_version="${major}.${minor}.${patch}"
            ;;
        *)
            [[ "$part" =~ $SEMVER_RE ]] || die "not major/minor/patch or a semver (X.Y.Z): \"$part\""
            new_version="$part"
            ;;
    esac

    local tag="$(tag_prefix)${new_version}"
    git rev-parse -q --verify "refs/tags/$tag" >/dev/null && die "tag $tag already exists"

    printf '%s\n' "$new_version" > "$VERSION_FILE"
    for_each_target _apply_one
    VERIFY_FAILURES=0
    for_each_target _verify_one
    [ "$VERIFY_FAILURES" -eq 0 ] || die "targets did not verify after apply"

    git commit --quiet -am "Release $new_version"

    # 3. tag + atomic push
    git tag -a "$tag" -m "Release $new_version"
    git push --atomic origin "$branch" "$tag"
    echo "released $new_version: pushed $branch and $tag"
}

usage() {
    cat >&2 <<'EOF'
usage: bump <command>

  major | minor | patch | <X.Y.Z>
                        guarded release: assert on the release branch, clean,
                        and in sync with origin; bump VERSION, stamp targets,
                        commit "Release X.Y.Z", tag, push branch + tag
                        atomically. CI publishes from the tag.
  current               print the version (from VERSION)
  apply                 write VERSION into every version.json target
  verify [<tag>]        assert all targets == VERSION (and == tag if given)
EOF
    exit 2
}

# --- dispatch ----------------------------------------------------------------

cmd="${1:-}"
shift || true
case "$cmd" in
    current) cmd_current "$@" ;;
    apply)   cmd_apply "$@" ;;
    verify)  cmd_verify "$@" ;;
    major|minor|patch) cmd_release "$cmd" ;;
    [0-9]*)  cmd_release "$cmd" ;;
    ""|-h|--help|help) usage ;;
    *) die "unknown command: $cmd (try --help)" ;;
esac
