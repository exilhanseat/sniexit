#!/bin/bash
# Delete untagged sniexit images from GHCR that no tagged image needs (run by ci.yml after each push to main).
#   GH_TOKEN, GITHUB_ACTOR, GITHUB_REPOSITORY as in GitHub Actions; DRY_RUN=1 only prints what would be deleted.
# A push to main moves :latest and leaves the previous image untagged. The amd64 and arm64 images behind a tag are
# untagged too, so "untagged" alone is not enough: everything a tagged index refers to is kept. If any tagged image
# cannot be read, nothing is deleted. Images younger than MIN_AGE are kept: another run may still be pushing them
# (the platform images arrive before the index that refers to them).
set -euo pipefail
MIN_AGE=${MIN_AGE:-86400}   # seconds
OWNER=${GITHUB_REPOSITORY%%/*} NAME=${GITHUB_REPOSITORY#*/}
API="users/$OWNER/packages/container/$NAME/versions"
TYPES='application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.v2+json, application/vnd.oci.image.manifest.v1+json'
die() { echo "prune-images: $*; nothing deleted" >&2; exit 1; }

versions=$(gh api --paginate "$API?per_page=100" | jq -s 'add') || die "cannot list the images"
tagged=$(jq -r '.[] | select(.metadata.container.tags | length > 0) | .name' <<<"$versions") || die "unexpected list of images"
[ -n "$tagged" ] || die "no tagged image found"

token=$(curl -fsS --retry 3 -u "$GITHUB_ACTOR:$GH_TOKEN" "https://ghcr.io/token?service=ghcr.io&scope=repository:$OWNER/$NAME:pull" | jq -er .token) \
  || die "no registry token"
keep=$tagged
for digest in $tagged; do
  manifest=$(curl -fsS --retry 3 -H "Authorization: Bearer $token" -H "Accept: $TYPES" "https://ghcr.io/v2/$OWNER/$NAME/manifests/$digest") \
    || die "cannot read tagged image $digest"
  children=$(jq -er 'if .manifests then .manifests[].digest elif .config then "" else error("no manifest") end' <<<"$manifest") \
    || die "unexpected manifest for $digest"
  keep+=$'\n'$children
done

old=$(jq -r --arg keep "$keep" --argjson age "$MIN_AGE" '($keep | split("\n")) as $k | .[]
  | select((.metadata.container.tags | length == 0) and (.name | IN($k[]) | not) and (.created_at | fromdateiso8601) < now - $age)
  | "\(.id) \(.name)"' <<<"$versions") || die "cannot select the images to delete"
[ -n "$old" ] || { echo "Nothing to delete."; exit 0; }
while read -r id digest; do
  [ "${DRY_RUN:-}" = 1 ] || gh api -X DELETE "$API/$id" </dev/null >/dev/null
  echo "${DRY_RUN:+would have }deleted $digest"
done <<<"$old"
