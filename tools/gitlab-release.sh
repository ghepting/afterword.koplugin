#!/usr/bin/env bash
# GitLab's release job (.gitlab-ci.yml): builds the zip as .github/workflows/release.yml does and
# publishes a GitLab release for the tag with it ("With GitHub down" in README.md).
#
#   CI_COMMIT_TAG=v1.2.3 DRY_RUN=1 tools/gitlab-release.sh   checks and builds only, anywhere
set -euo pipefail
cd "$(dirname "$0")/.."

plugin=afterword.koplugin
tag="${CI_COMMIT_TAG:?no tag}"
version="${tag#v}"

# The tag must be the version release-please would have released, so GitHub can take it over afterwards.
manifest="$(sed -n 's/.*"\.": *"\([^"]*\)".*/\1/p' .release-please-manifest.json)"
meta="$(sed -n 's/.*version = "\([^"]*\)".*x-release-please-version.*/\1/p' "$plugin/_meta.lua")"
if [ "$manifest" != "$version" ] || [ "$meta" != "$version" ]; then
    echo "$tag: .release-please-manifest.json says $manifest and _meta.lua $meta; release a commit with both at $version" >&2
    exit 1
fi

rm -f "$plugin.zip"
zip -qr "$plugin.zip" "$plugin"

# This version's CHANGELOG section, if it has one.
notes="$(awk -v v="$version" '/^##+ \[?[0-9]/ { p = index($0, "[" v "]") > 0 || $2 == v } p' CHANGELOG.md | tail -n +2)"
[ -n "$notes" ] || notes="Released on GitLab while GitHub was down."

if [ -n "${DRY_RUN:-}" ]; then
    unzip -l "$plugin.zip" | tail -1
    printf 'would release %s with notes:\n%s\n' "$tag" "$notes"
    exit 0
fi

api="$CI_API_V4_URL/projects/$CI_PROJECT_ID"
package="$api/packages/generic/$plugin/$version/$plugin.zip"
curl -fsS --header "JOB-TOKEN: $CI_JOB_TOKEN" --upload-file "$plugin.zip" "$package" > /dev/null
jq -n --arg tag "$tag" --arg notes "$notes" --arg url "$package" --arg name "$plugin.zip" \
    '{tag_name: $tag, name: $tag, description: $notes, assets: {links: [{name: $name, url: $url, link_type: "package"}]}}' |
    curl -fsS --header "JOB-TOKEN: $CI_JOB_TOKEN" --header "Content-Type: application/json" --data @- "$api/releases" > /dev/null
echo "released $tag on GitLab with $plugin.zip"
