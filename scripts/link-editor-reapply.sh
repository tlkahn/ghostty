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
# usage: scripts/link-editor-reapply.sh [--from REF] [--no-install] [TAG]
#
#   TAG           release to patch, e.g. v1.4.1. Default: v + the version
#                 of the installed app. The local build reports 0.1, so
#                 with a patched app installed and no TAG there is nothing
#                 to do.
#   --from REF    where the patch lives. Default: the newest fork/local-v*
#                 branch. The patch is the commits on REF since its own v*
#                 tag.
#   --no-install  stop after the build.
#
# Remotes: origin is upstream Ghostty (for tags), fork holds local-v*.
# It never quits Ghostty and never pushes. LINK_EDITOR_APP overrides the
# app path (default /Applications/Ghostty.app).

set -euo pipefail

APP=${LINK_EDITOR_APP:-/Applications/Ghostty.app}
from=""
install=1
tag=""

red() { printf '\033[1;31m%s\033[0m\n' "$*" >&2; }
die() {
    red "link-editor-reapply: $*"
    exit 1
}
info() { printf '\033[1m==> %s\033[0m\n' "$*"; }

while [ $# -gt 0 ]; do
    case "$1" in
    --from)
        [ $# -ge 2 ] || die "--from needs a ref"
        from=$2
        shift 2
        ;;
    --no-install)
        install=0
        shift
        ;;
    -h | --help)
        sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'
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

case "$tag" in
v[0-9]*)
    info "Fetching tag $tag from origin"
    git fetch --quiet --no-tags origin "refs/tags/$tag:refs/tags/$tag" ||
        die "cannot fetch tag $tag from origin"
    ;;
esac
info "Fetching the patch branches from fork"
git fetch --quiet fork || die "cannot fetch fork"
git rev-parse --verify --quiet "$tag^{commit}" >/dev/null || die "unknown target: $tag"

# Patch.
if [ -z "$from" ]; then
    from=$(git for-each-ref --sort=-version:refname --count=1 \
        --format='%(refname:short)' 'refs/remotes/fork/local-v*')
    [ -n "$from" ] || die "no fork/local-v* branch: pass --from"
fi
git rev-parse --verify --quiet "$from^{commit}" >/dev/null || die "unknown patch ref: $from"
base=$(git describe --tags --abbrev=0 --match 'v[0-9]*' "$from") ||
    die "no v* tag below $from"
commits=$(git rev-list --reverse "$base..$from")
[ -n "$commits" ] || die "$from has no commits on top of $base"
count=$(printf '%s\n' "$commits" | wc -l | tr -d ' ')

branch=local/link-editor-$tag
git rev-parse --verify --quiet "refs/heads/$branch" >/dev/null &&
    die "branch $branch already exists: delete it or pass another TAG"
start=$(git symbolic-ref --quiet --short HEAD || git rev-parse HEAD)

info "Applying $count commit(s) from $from ($base..) on $tag as $branch"
git switch --quiet -c "$branch" "$tag"
# shellcheck disable=SC2086 # one commit id per word
if ! git cherry-pick $commits >/dev/null 2>&1; then
    failed=$(git rev-parse --short CHERRY_PICK_HEAD 2>/dev/null || echo '?')
    conflicts=$(git diff --name-only --diff-filter=U)
    git cherry-pick --abort 2>/dev/null || true
    git switch --quiet "$start"
    git branch --quiet -D "$branch"
    red "================================================================"
    red "CONFLICT: the link-editor patch does not apply on $tag."
    red "Commit $failed from $from conflicts in:"
    printf '%s\n' "${conflicts:-  (no conflicting files listed)}" | sed 's/^/    /' >&2
    red "Nothing was changed: back on $start, $APP untouched."
    red "To resolve by hand: git switch -c $branch $tag && git cherry-pick $base..$from"
    red "================================================================"
    exit 1
fi

info "Testing src/os/link_target.zig"
zig test src/os/link_target.zig || die "link_target tests failed on $branch: $APP untouched"

info "Building ReleaseFast"
zig build -Doptimize=ReleaseFast || die "the build failed on $branch: $APP untouched"
built=$root/macos/build/ReleaseLocal/Ghostty.app
[ -d "$built" ] || die "no app at $built: $APP untouched"
# Capture first: `grep -q` exits early, which would fail the pipe.
docs=$("$built/Contents/MacOS/ghostty" +show-config --default --docs 2>/dev/null) || true
grep -q '^link-editor' <<<"$docs" ||
    die "the build has no link-editor option: $APP untouched"

if [ "$install" -eq 0 ]; then
    info "Built $built (not installed, --no-install)."
else
    info "Installing over $APP"
    rm -rf "$APP.new" "$APP.old"
    ditto "$built" "$APP.new" || die "cannot copy to $APP.new: $APP untouched"
    if [ -d "$APP" ]; then mv "$APP" "$APP.old"; fi
    mv "$APP.new" "$APP" || {
        if [ -d "$APP.old" ]; then mv "$APP.old" "$APP"; fi
        die "cannot move the new app into place: old app restored"
    }
    rm -rf "$APP.old"
    info "Installed. Restart Ghostty to use it."
fi

cat <<EOF
Branch: $branch (local only). For next time, publish it as the patch base:
  git push fork $branch:local-$tag
EOF
