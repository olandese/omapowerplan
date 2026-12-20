#!/bin/bash

# Bump Omapowerplan's version, check it, commit it and tag it.
#
#   scripts/release.sh patch|minor|major|X.Y.Z [--notes FILE] [--push] [-- <git commit options>]
#
# The version goes into manifest.json and package.json. The tests and
# `omarchy plugin validate` run on the result; if either fails, both files go
# back as they were. Then it commits "Release X.Y.Z" and makes the annotated
# tag vX.Y.Z, whose message is the release notes the GitHub release shows:
# the commits since the last release, opened in your editor first when run
# from a terminal, or what --notes FILE holds. Without --push it stops there,
# so the notes can still be changed (git tag -a -f vX.Y.Z); with it, main and
# the tag are pushed together, and .github/workflows/release.yml publishes the
# release. Options after -- go to git commit, such as --trailer or -S.

set -euo pipefail

usage() {
  echo "Usage: scripts/release.sh patch|minor|major|X.Y.Z [--notes FILE] [--push] [-- <git commit options>]" >&2
  exit 2
}

fail() {
  echo "release: $*" >&2
  exit 1
}

bump=""
push=false
notes_file=""
commit_options=()
while (( $# )); do
  case $1 in
    --push) push=true; shift ;;
    --notes) notes_file=${2:-}; [[ -n $notes_file ]] || usage; shift 2 ;;
    --) shift; commit_options=("$@"); break ;;
    patch | minor | major) [[ -z $bump ]] || usage; bump=$1; shift ;;
    [0-9]*) [[ -z $bump ]] || usage; bump=$1; shift ;;
    *) usage ;;
  esac
done
[[ -n $bump ]] || usage

[[ -z $notes_file ]] || notes_file=$(realpath "$notes_file")
[[ -z $notes_file || -s $notes_file ]] || fail "no release notes in $notes_file"
cd "$(dirname "$0")/.."

[[ $(git branch --show-current) == main ]] || fail "releases are made from main"
[[ -z $(git status --porcelain) ]] || fail "the working tree has changes: commit or stash them first"
git fetch --quiet --tags origin main
git merge-base --is-ancestor origin/main HEAD || fail "main is behind origin/main: pull first"

current=$(jq -r .version manifest.json)
[[ $current =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]] || fail "manifest.json's version is not X.Y.Z: $current"
[[ $(jq -r .version package.json) == "$current" ]] || fail "manifest.json and package.json have different versions"
major=${BASH_REMATCH[1]} minor=${BASH_REMATCH[2]} patch=${BASH_REMATCH[3]}
case $bump in
  major) version="$((major + 1)).0.0" ;;
  minor) version="$major.$((minor + 1)).0" ;;
  patch) version="$major.$minor.$((patch + 1))" ;;
  *) version=$bump ;;
esac
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "not a version: $version"
[[ $version != "$current" && $(printf '%s\n' "$current" "$version" | sort -V | tail -1) == "$version" ]] ||
  fail "$version does not come after $current"
tag="v$version"
! git rev-parse -q --verify "refs/tags/$tag" >/dev/null || fail "$tag already exists"

# The last release, and what has happened since: the release notes, unless
# --notes gives them.
previous=$(git describe --tags --abbrev=0 2>/dev/null || true)
changes=$(git log --no-merges --invert-grep --grep='^Release [0-9]' --format='- %s (%h)' "${previous:+$previous..}HEAD")
[[ -n $changes ]] || fail "nothing has changed since $previous"
if [[ -n $notes_file ]]; then
  notes=$(<"$notes_file")
else
  notes=$(printf '### Changes\n\n%s' "$changes")
fi

echo "Releasing $version (was $current${previous:+, last tagged $previous})"

# Only the version line changes, so the files keep their layout.
restore() { git checkout -- manifest.json package.json; }
trap 'restore; fail "stopped; manifest.json and package.json are back at $current"' ERR
for file in manifest.json package.json; do
  sed -i "0,/\"version\": \"$current\"/s//\"version\": \"$version\"/" "$file"
  [[ $(jq -r .version "$file") == "$version" ]] || false
done

npm test
if command -v omarchy >/dev/null; then
  omarchy plugin validate .
else
  echo "release: omarchy is not installed here, so the plugin was not validated" >&2
fi
trap - ERR

git commit --quiet "${commit_options[@]}" -m "Release $version" -- manifest.json package.json
message=$(mktemp)
printf 'Omapowerplan %s\n\n%s\n' "$version" "$notes" > "$message"
# From a terminal, the notes open in the editor before they are kept. Git
# drops comment lines from a tag message, which are # by default: that would
# take the notes' Markdown headings, so its comments start with ; instead.
edit=()
[[ -n $notes_file || ! -t 0 || ! -t 1 ]] || edit=(-e)
git -c core.commentChar=";" tag -a "$tag" "${edit[@]}" -F "$message"
rm -f "$message"
[[ -n $(git tag -l --format='%(contents:body)' "$tag" | tr -d '[:space:]') ]] || {
  git tag -d "$tag" >/dev/null
  fail "the release notes are empty, so $tag was not kept; the Release $version commit stays: tag it again"
}

echo
echo "Committed and tagged $tag. The release notes:"
git tag -l --format='%(contents:body)' "$tag"
if $push; then
  git push --atomic origin main "$tag"
  echo "Pushed: the Release workflow publishes $tag."
else
  echo "To publish: git push --atomic origin main $tag"
fi
