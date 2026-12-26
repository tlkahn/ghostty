#!/usr/bin/env bash
# Re-apply the local link-editor patch on an official Ghostty release.
# (Local patch, not in upstream Ghostty.)
#
# Run this by hand after an official update has replaced the patched app.
# It branches from the release tag, cherry-picks the patch, runs the
# link_target tests, builds ReleaseFast and installs the result over
# /Applications/Ghostty.app. It stops loudly at the first problem and then
# leaves the installed app alone.
#
# usage: scripts/link-editor-reapply.sh [--from REF [--base TAG]] [--no-install] [TAG]
#
#   TAG           release tag to patch, e.g. v1.4.1. Default: v + the
#                 version of the installed app. The local build reports
#                 0.1, so with a patched app installed and no TAG there is
#                 nothing to do.
#   --from REF    where the patch lives. Default: the newest fork/local-v*
#                 branch (after a pruning fetch). The patch is the commits
#                 on REF since its base tag.
#   --base TAG    the base tag of REF. Default for a local-vX branch: vX.
#                 Required for any other REF.
#   --no-install  stop after the build.
#
# Remotes: origin is upstream Ghostty (for tags), fork holds local-v*.
# It never quits Ghostty and never pushes. LINK_EDITOR_APP overrides the
# app path (default /Applications/Ghostty.app).

set -euo pipefail

APP=${LINK_EDITOR_APP:-/Applications/Ghostty.app}
from=""
base=""
install=1
tag=""

red() { printf '\033[1;31m%s\033[0m\n' "$*" >&2; }
die() {
    red "link-editor-reapply: $*"
    exit 1
}
info() { printf '\033[1m==> %s\033[0m\n' "$*"; }

# Strip trailing slashes, so sibling paths stay beside the app.
while [ "${APP%/}" != "$APP" ]; do APP=${APP%/}; done
case "$APP" in
*?.app) ;;
*) die "the app path must end in .app: '$APP'" ;;
esac

while [ $# -gt 0 ]; do
    case "$1" in
    --from)
        [ $# -ge 2 ] || die "--from needs a ref"
        from=$2
        shift 2
        ;;
    --base)
        [ $# -ge 2 ] || die "--base needs a tag"
        base=$2
        shift 2
        ;;
    --no-install)
        install=0
        shift
        ;;
    -h | --help)
        sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'
        exit 0
        ;;
    -*) die "unknown option: $1" ;;
    *)
        [ -z "$tag" ] || die "only one TAG"
        tag=$1
        shift
        ;;
    esac
done

# Checks.
command -v zig >/dev/null || die "zig is not on PATH"
root=$(git rev-parse --show-toplevel 2>/dev/null) || die "not inside the Ghostty repo"
cd "$root"
[ -f src/os/link_target.zig ] || die "$root is not the patched Ghostty repo"
if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
    die "the working tree has changes: commit or stash them first"
fi

# Target.
if [ -z "$tag" ]; then
    [ -d "$APP" ] || die "$APP not found: pass a TAG"
    version=$(defaults read "$APP/Contents/Info" CFBundleShortVersionString) ||
        die "cannot read the version of $APP: pass a TAG"
    if [ "$version" = "0.1" ]; then
        info "$APP reports version 0.1: it is already a local build. Nothing to do (pass a TAG to force)."
        exit 0
    fi
    tag=v$version
fi

# A release tag, fetched from origin and resolved to a commit id, so a
# branch with the same name cannot be picked instead.
fetch_tag() {
    case "$1" in
    v[0-9]*) ;;
    *) die "not a release tag such as v1.4.1: '$1'" ;;
    esac
    git fetch --quiet --no-tags origin "refs/tags/$1:refs/tags/$1" ||
        die "cannot fetch tag $1 from origin"
    git rev-parse --verify --quiet "refs/tags/$1^{commit}" || die "unknown tag: $1"
}

info "Fetching tag $tag from origin"
target=$(fetch_tag "$tag")
info "Fetching the patch branches from fork"
git fetch --quiet --prune fork || die "cannot fetch fork"

# Patch.
if [ -z "$from" ]; then
    from=$(git for-each-ref --sort=-version:refname --count=1 \
        --format='%(refname:short)' 'refs/remotes/fork/local-v*')
    [ -n "$from" ] || die "no fork/local-v* branch: pass --from"
fi
from_id=$(git rev-parse --verify --quiet "$from^{commit}") || die "unknown patch ref: $from"
if [ -z "$base" ]; then
    case "${from##*/}" in
    local-v[0-9]*)
        base=${from##*/}
        base=${base#local-}
        ;;
    *) die "pass --base TAG: $from is not a local-vX branch" ;;
    esac
fi
info "Fetching base tag $base from origin"
base_id=$(fetch_tag "$base")
git merge-base --is-ancestor "$base_id" "$from_id" || die "$base is not below $from"
commits=$(git rev-list --reverse "$base_id..$from_id")
[ -n "$commits" ] || die "$from has no commits on top of $base"
count=$(printf '%s\n' "$commits" | wc -l | tr -d ' ')

branch=local/link-editor-$tag
git rev-parse --verify --quiet "refs/heads/$branch" >/dev/null &&
    die "branch $branch already exists: delete it or pass another TAG"
if start=$(git symbolic-ref --quiet --short HEAD); then
    detached=0
else
    start=$(git rev-parse HEAD)
    detached=1
fi
go_back() {
    if [ "$detached" -eq 1 ]; then
        git switch --quiet --detach "$start"
    else
        git switch --quiet "$start"
    fi
}

info "Applying $count commit(s) from $from ($base..) on $tag as $branch"
git switch --quiet -c "$branch" "$target"
errlog=$(mktemp)
# shellcheck disable=SC2086 # one commit id per word
if ! git cherry-pick $commits >/dev/null 2>"$errlog"; then
    failed=$(git rev-parse --short CHERRY_PICK_HEAD 2>/dev/null || echo '?')
    conflicts=$(git diff --name-only --diff-filter=U)
    git cherry-pick --abort >/dev/null 2>&1 || true
    where="back on $start"
    if ! go_back; then
        where="could not switch back to $start: still on $branch"
    elif ! git branch --quiet -D "$branch"; then
        where="$where, but branch $branch is left over"
    fi
    red "================================================================"
    if [ -n "$conflicts" ]; then
        red "CONFLICT: the link-editor patch does not apply on $tag."
        red "Commit $failed from $from conflicts in:"
        printf '%s\n' "$conflicts" | sed 's/^/    /' >&2
    else
        red "CHERRY-PICK FAILED on $tag (commit $failed from $from), with no conflict. Git said:"
        sed 's/^/    /' "$errlog" >&2
    fi
    red "Nothing was applied: $where. $APP untouched."
    red "To retry by hand: git switch -c $branch $tag && git cherry-pick $base..$from"
    red "================================================================"
    rm -f "$errlog"
    exit 1
fi
rm -f "$errlog"

info "Testing src/os/link_target.zig"
zig test src/os/link_target.zig || die "link_target tests failed on $branch: $APP untouched"

info "Building ReleaseFast"
zig build -Doptimize=ReleaseFast || die "the build failed on $branch: $APP untouched"
built=$root/macos/build/ReleaseLocal/Ghostty.app
[ -d "$built" ] || die "no app at $built: $APP untouched"
# Capture first: `grep -q` exits early, which would fail the pipe.
docs=$("$built/Contents/MacOS/ghostty" +show-config --default --docs 2>/dev/null) ||
    die "the built ghostty failed to run +show-config: $APP untouched"
grep -q '^link-editor' <<<"$docs" ||
    die "the build has no link-editor option: $APP untouched"

if [ "$install" -eq 0 ]; then
    info "Built $built (not installed, --no-install)."
else
    info "Installing over $APP"
    # Stage in a folder of our own beside the app: only it is ever deleted,
    # and the renames stay on one volume.
    stage=$(mktemp -d "$(dirname "$APP")/.ghostty-reapply.XXXXXX") ||
        die "cannot create a staging folder beside $APP: $APP untouched"
    backup=$stage/old.app
    ditto "$built" "$stage/new.app" || {
        rm -rf "$stage"
        die "cannot copy the build next to $APP: $APP untouched"
    }
    # If the swap is interrupted, put the old app back.
    restore_app() {
        if [ ! -e "$APP" ] && [ -d "$backup" ]; then
            mv "$backup" "$APP" && red "interrupted: the old app is back at $APP"
        fi
    }
    trap restore_app EXIT
    trap 'exit 130' INT TERM
    if [ -d "$APP" ]; then
        mv "$APP" "$backup" || {
            trap - EXIT INT TERM
            rm -rf "$stage"
            die "cannot move the old app aside: $APP untouched"
        }
    fi
    if ! mv "$stage/new.app" "$APP"; then
        restore_app
        trap - EXIT INT TERM
        [ -d "$backup" ] && die "cannot move the new app into place, and the old app is still at $backup"
        rm -rf "$stage"
        die "cannot move the new app into place: the old app is back"
    fi
    trap - EXIT INT TERM
    rm -rf "$stage"
    info "Installed. Restart Ghostty to use it."
fi

cat <<EOF
Branch: $branch (local only). For next time, publish it as the patch base:
  git push fork $branch:local-$tag
EOF
