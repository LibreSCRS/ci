#!/usr/bin/env bash
# SPDX-License-Identifier: LGPL-2.1-or-later
# run-selftests.sh -- run every self-test a repository ships, and make each one
# say what it measured. One runner for this repository and for every consumer:
# with --root (or REPO_ROOT) it judges that checkout -- the consumer's own,
# repository-specific self-tests -- and without either it judges the checkout
# this script lives in. A consumer's root is never taken from this script's
# location, which is a checkout of LibreSCRS/ci.
#
# Property, not proxy: a self-test nothing executes proves the same as no
# self-test at all, and a runner that only reads exit codes accepts `exit 0` as
# a body. So this asks two things of every self-test:
#
#   * it exits 0, and
#   * its last line of stdout is    selftest: <n> cases, <r> red-proved
#     with n > 0 and r > 0, where r counts the cases in which the GATE returned
#     non-zero on a perturbed input. A proof that never saw the gate fail is a
#     claim about the gate's happy path.
#
# The set is chosen by pathspec rather than by a list here, so a self-test
# added under a scanned path is run without anyone registering it.
#
# Interpreter by extension, never a guess: a Python self-test run under bash
# prints a syntax error and exits non-zero, which reads as a failing gate
# rather than a mis-run one. An extension with no interpreter is exit 2.
#
# Two kinds, by file name. `*.selftest.*` (default) is quick and runs on every
# platform's leg. `*.dockertest.*` (--kind docker) runs distribution
# containers for up to an hour each, so it runs in jobs of its own; --only
# <file name> picks one of them, one CI leg per file. The trailer rule below
# holds for both kinds.
#
# Usage:
#   run-selftests.sh [--root <checkout>] [--kind default|docker] [--only <file name>]
#
# Exit codes -- a consumer writes the condition as `rc = 0`, never "not 1":
#
#   0  every self-test passed and proved a red case
#   1  one of them failed, or ran no case, or proved no red case
#   2  cannot measure: bad usage, no root, no self-tests found, --only naming
#      none of the kind, nothing judged on this platform, an interpreter is
#      missing, an unknown extension, or a self-test itself said it could not
#      judge
set -uo pipefail

if [ "${BASH_VERSINFO[0]:-0}" -lt 4 ]; then
    echo "FATAL: bash ${BASH_VERSION:-?} is older than 4 -- cannot measure" >&2
    exit 2
fi

root=""
kind=default
only=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --root) [ "$#" -ge 2 ] || { echo "FATAL: --root needs a directory" >&2; exit 2; }
                root="$2"; shift 2 ;;
        --kind) [ "$#" -ge 2 ] || { echo "FATAL: --kind needs default or docker" >&2; exit 2; }
                kind="$2"; shift 2 ;;
        --only) [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "FATAL: --only needs a file name" >&2; exit 2; }
                only="$2"; shift 2 ;;
        *) echo "FATAL: usage: $(basename -- "$0") [--root <checkout>] [--kind default|docker] [--only <file name>]" >&2
           exit 2 ;;
    esac
done
case "$kind" in
    default) want='selftest' other='dockertest' ;;
    docker) want='dockertest' other='selftest' ;;
    *) echo "FATAL: --kind '$kind' is neither default nor docker" >&2; exit 2 ;;
esac
case "$only" in
    */*) echo "FATAL: --only takes a file name, not a path: $only" >&2; exit 2 ;;
esac
root="${root:-${REPO_ROOT:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)}}"
repo="$(git -C "$root" rev-parse --show-toplevel 2>/dev/null || true)"
[ -n "$repo" ] || { echo "FATAL: $root is not a git checkout -- cannot measure" >&2; exit 2; }
cd "$repo" || { echo "FATAL: cannot enter $repo" >&2; exit 2; }

# One pathspec for every repository: `packaging/`, `scripts/`, `Scripts/`,
# `e2e/` and `actions/` are here because self-tests live in all of them
# somewhere in this project, and a pathspec that differed per repository is how
# four of them once stopped being counted.
mapfile -t scanned < <(git ls-files -- \
    'ci/*' 'tools/*' 'packaging/*' 'scripts/*' 'Scripts/*' 'e2e/*' 'actions/*' | sort)
tests=()
for t in "${scanned[@]}"; do
    case "${t##*/}" in
        *".$want."*) [ -z "$only" ] || [ "${t##*/}" = "$only" ] && tests+=("$t") ;;
    esac
done

if [ "${#tests[@]}" -eq 0 ]; then
    if [ -z "$only" ]; then
        echo "FATAL: no ${want}s found under the scanned paths -- wrong root?" >&2
        exit 2
    fi
    # Name the file of the other kind, so a leg pointed at a quick self-test
    # says why it ran nothing.
    hint=""
    for t in "${scanned[@]}"; do
        [ "${t##*/}" = "$only" ] && [[ "$only" == *".$other."* ]] && hint=" ($t is a $other)"
    done
    echo "FATAL: no $want is named $only$hint -- cannot measure" >&2
    exit 2
fi

# Interpreters first, all of them, before running anything: a tool this host
# does not have is "I cannot judge", never a pass and never a silent skip.
declare -A interp=()
for t in "${tests[@]}"; do
    case "$t" in
        *.py) interp[$t]="python3" ;;
        *.sh) interp[$t]="bash" ;;
        *) echo "FATAL: $t: no interpreter for this extension" >&2; exit 2 ;;
    esac
done
while IFS= read -r tool; do
    command -v "$tool" >/dev/null 2>&1 \
        || { echo "FATAL: $tool is not on PATH -- cannot run the self-tests that need it" >&2; exit 2; }
done < <(printf '%s\n' "${interp[@]}" | sort -u)

work="$(mktemp -d "/var/tmp/run-selftests.XXXXXX")" \
    || { echo "FATAL: cannot create a temporary directory -- cannot measure" >&2; exit 2; }
trap 'rm -rf "$work"' EXIT
out="$work/out"
err="$work/err"

sum_cases=0
sum_red=0
failed=0
unjudged=0
skipped=0

# A self-test may declare, as data in its first lines, the platforms its gate
# runs on:   # selftest-platforms: linux
# Elsewhere it is not run, and it says so on its own line and in the total --
# a gate built for Linux tarballs is not judged by a macOS filesystem, whose
# readdir() order hides the very defect it looks for. No declaration: every
# platform. The other leg of the same CI runs it, so nothing goes unjudged.
platform="$(uname -s | tr '[:upper:]' '[:lower:]')"

for t in "${tests[@]}"; do
    decl="$(head -n 15 "$t" | sed -n 's/^# selftest-platforms: *//p' | head -n 1)"
    if [ -n "$decl" ] && [[ " $decl " != *" $platform "* ]]; then
        printf 'skip  %-58s declared for: %s\n' "$t" "$decl"
        skipped=$((skipped + 1))
        continue
    fi
    # The status is taken from the `if` itself. Reading $? after a `case` is how
    # the barrier's counter came to report N/N while a self-test was failing.
    # stdout and stderr stay apart: the trailer is the last line of STDOUT, and
    # a self-test that writes a warning to stderr afterwards must not read as a
    # missing trailer.
    if "${interp[$t]}" "$t" >"$out" 2>"$err"; then st=0; else st=$?; fi
    last="$(tail -n 1 "$out")"

    if [ "$st" = 2 ]; then
        printf 'CANNOT JUDGE  %s (exit 2)\n' "$t"
        tail -n 5 "$out" "$err" | sed 's/^/  | /' 
        unjudged=1
        continue
    fi
    if [ "$st" != 0 ]; then
        printf 'FAIL  %s (exit %s)\n' "$t" "$st"
        tail -n 10 "$out" "$err" | sed 's/^/  | /' 
        # A failed case can sit far above the tail; name every one of them.
        grep -n -A 3 '^ *FAIL' "$out" | head -n 60 | sed 's/^/  ! /'
        failed=1
        continue
    fi

    if [[ ! "$last" =~ ^selftest:\ ([0-9]+)\ cases,\ ([0-9]+)\ red-proved$ ]]; then
        printf 'FAIL  %s exits 0 but its last line is not the canonical trailer\n' "$t"
        printf '  | last line: %s\n' "$last"
        failed=1
        continue
    fi
    n="${BASH_REMATCH[1]}"
    r="${BASH_REMATCH[2]}"
    if [ "$n" -eq 0 ]; then
        printf 'FAIL  %s ran no case\n' "$t"
        failed=1
        continue
    fi
    if [ "$r" -eq 0 ]; then
        printf 'FAIL  %s proved no red case -- it never saw the gate fail\n' "$t"
        failed=1
        continue
    fi
    sum_cases=$((sum_cases + n))
    sum_red=$((sum_red + r))
    printf 'ok    %-58s %s cases, %s red-proved\n' "$t" "$n" "$r"
done

printf 'run-selftests: %s %ss, %s cases, %s red-proved%s\n' \
    "$(( ${#tests[@]} - skipped ))" "$want" "$sum_cases" "$sum_red" \
    "$([ "$skipped" = 0 ] || printf ', %s not for %s' "$skipped" "$platform")"

[ "$failed" = 0 ] || exit 1
[ "$unjudged" = 0 ] || exit 2
# Every selected self-test skipped for this platform judged nothing: a leg
# that ran none of its tests is not green.
if [ "${#tests[@]}" -eq "$skipped" ]; then
    echo "FATAL: every selected $want is declared for another platform -- nothing was judged" >&2
    exit 2
fi
exit 0
