#!/usr/bin/env bash
# Create the two deterministic git fixture repos a GUI completion run needs.
#
# WHY this script exists (and why git is not optional):
#   pi's file completion (`FilesCache`) lists a project's files via git, so a
#   fixture directory that was never `git add`-ed completes to nothing — every
#   assertion then runs against an empty menu and "passes" because nothing was
#   drawn. The original GUI run hit exactly that after hand-creating the repos:
#   the popup was empty, `check` compared "" with "", and the recipe that was
#   supposed to prove directory-first order proved nothing. This script commits
#   each fixture so the cache has something to list, and prints the commit it
#   made as evidence a run script can assert on.
#
# FIXTURES
#   casefix  init.lua + INIT.md — case sensitivity: `@INIT` must match INIT.md
#            only, never init.lua (fuzzy matching is case-insensitive, the
#            filter that distinguishes them is not).
#   iconfix  package.json, a.json, Makefile, src/main.lua — icon provider
#            coverage (json / make / lua / plain file, plus a directory) and
#            codepoint stability: the same label must keep the same glyph.
#
# SAFETY (a reset here is `rm -rf`, so it never guesses)
#   * Only `$RUN/fixtures/<name>` is ever touched; `RUN` defaults to
#     /tmp/pi_gui_fixtures and an empty or `/` value is refused outright.
#   * Each fixture dir carries a `.gui-fixture` sentinel written before the
#     files. A directory is removed only when that sentinel exists, so a wrong
#     `RUN=` cannot delete a real project that happens to share the path.
#   * The sentinel is listed in `.git/info/exclude`, so it is invisible to
#     `git status --porcelain` and to `git add -A` — the fixture stays clean
#     (the GUI acceptance checklist asserts a clean tree).
#
# USAGE
#   bash gui_fixtures.sh                 # create if absent, reuse if committed
#   RUN=/tmp/my_run bash gui_fixtures.sh # fixtures under $RUN/fixtures
#   bash gui_fixtures.sh --reset         # delete (sentinel-checked) and rebuild
#
# Prints one absolute path and one `git log --oneline -1` evidence line per
# fixture. Exits 0 on success; 2 on a refused/unsafe invocation.
#
# The run script then asserts the evidence, never the intent:
#   check "casefix committed" "$(git -C "$FIXTURE_CASEFIX" rev-parse --short HEAD)" "$CASE_SHA"
set -euo pipefail

die() {
    printf 'gui_fixtures: %s\n' "$*" >&2
    exit 2
}

usage() {
    # Print the header comment block only: from line 2 until the first line
    # that is not a comment (`set -euo pipefail`), with the `# ` stripped.
    awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "${BASH_SOURCE[0]}"
}

# `${RUN-}` (not `${RUN:-}`) on purpose: an UNSET RUN gets the default, but an
# explicitly empty `RUN=` is refused below instead of silently falling back — a
# caller that blanked the variable is not asking for this default.
RUN=${RUN-/tmp/pi_gui_fixtures}
# Normalise trailing slashes so `/tmp/x/` and `/tmp/x` are the same run root.
RUN=${RUN-/tmp/pi_gui_fixtures}
[ -n "$RUN" ] || die "RUN is empty — refusing to guess a working directory"
[ "$RUN" != "/" ] || die "RUN=/ — refusing to create fixtures at the filesystem root"
# Normalise trailing slashes so `/tmp/x//` and `/tmp/x` are the same run root
# (never trimming past a lone `/`, which is refused above).
while [ "${#RUN}" -gt 1 ] && [ "${RUN%/}" != "$RUN" ]; do RUN=${RUN%/}; done
[ "$RUN" != "/" ] || die "RUN=/ — refusing to create fixtures at the filesystem root"
case "$RUN" in
    /*) ;;
    *) die "RUN must be an absolute path, got '$RUN'" ;;
esac

RESET=0
for arg in "$@"; do
    case "$arg" in
        --reset) RESET=1 ;;
        -h | --help)
            usage
            exit 0
            ;;
        *) die "unknown argument '$arg' (try --help)" ;;
    esac
done

FIXROOT=$RUN/fixtures
mkdir -p "$FIXROOT"

COMMIT_ENV=(
    -c user.name="pi gui fixture"
    -c user.email="fixture@pi.invalid"
    -c commit.gpgsign=false
)

# write_sentinel <dir>: mark the directory as ours BEFORE anything else lands in
# it, so an interrupted run can still be safely reset.
write_sentinel() {
    : >"$1/.gui-fixture"
}

# commit_repo <dir>: git init + add + commit, printing the resulting log line.
# The sentinel is excluded first: `git add -A` runs after it exists.
commit_repo() {
    local dir=$1
    git -C "$dir" -c init.defaultBranch=main init --quiet
    printf '.gui-fixture\n' >>"$dir/.git/info/exclude"
    git -C "$dir" add -A
    git -C "$dir" "${COMMIT_ENV[@]}" commit --quiet -m fixture
    git -C "$dir" log --oneline -1
}

# discard <dir>: the only rm -rf in this script, gated on the sentinel.
discard() {
    local dir=$1
    [ -e "$dir" ] || return 0
    [ -f "$dir/.gui-fixture" ] || die "refusing to remove '$dir' — no .gui-fixture sentinel (not created by this script?)"
    rm -rf -- "$dir"
    echo "reset: removed $dir"
}

make_casefix() {
    local dir=$1
    mkdir -p "$dir"
    write_sentinel "$dir"
    cat >"$dir/init.lua" <<'LUA'
-- Lower-case neighbour of INIT.md: `@INIT` must not complete to this file.
return {}
LUA
    cat >"$dir/INIT.md" <<'MD'
# INIT

Upper-case fixture file. `@INIT` matches this file and never `init.lua`,
which is what pins the case filter in the completion menu.
MD
    commit_repo "$dir"
}

make_iconfix() {
    local dir=$1
    mkdir -p "$dir/src"
    write_sentinel "$dir"
    cat >"$dir/package.json" <<'JSON'
{
  "name": "iconfix",
  "private": true,
  "version": "0.0.0"
}
JSON
    cat >"$dir/a.json" <<'JSON'
{
  "fixture": "icons"
}
JSON
    cat >"$dir/Makefile" <<'MAKE'
# Icon fixture: a Makefile must render with its own glyph, not a generic one.
fixture:
	@echo iconfix
MAKE
    cat >"$dir/src/main.lua" <<'LUA'
-- Icon fixture: a nested lua file (directory + file rows in one menu).
return { name = "main" }
LUA
    commit_repo "$dir"
}

# ensure <name> <maker>: reset/reuse/rebuild, then report path + commit.
ensure() {
    local name=$1 maker=$2 dir=$FIXROOT/$1 line
    if [ "$RESET" = 1 ]; then
        discard "$dir"
    elif [ -e "$dir" ] && [ ! -f "$dir/.gui-fixture" ]; then
        die "refusing to touch '$dir' — it exists without a .gui-fixture sentinel"
    fi

    if [ -d "$dir/.git" ] && git -C "$dir" rev-parse --verify --quiet HEAD >/dev/null; then
        echo "$name (reused): $dir"
    else
        [ -e "$dir" ] && discard "$dir"
        "$maker" "$dir" >/dev/null
        echo "$name (created): $dir"
    fi

    # Evidence, not intent: a run script asserts on this line's value.
    line=$(git -C "$dir" log --oneline -1)
    printf '  committed: %s\n' "$line"
    printf '  FIXTURE_%s=%s\n' "$(printf '%s' "$name" | tr '[:lower:]' '[:upper:]')" "$dir"
}

echo "fixtures: $FIXROOT"
ensure casefix make_casefix
ensure iconfix make_iconfix
echo "gui_fixtures: 2 fixture(s) ready under $FIXROOT"
