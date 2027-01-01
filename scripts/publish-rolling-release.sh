#!/usr/bin/env bash
# Replace a rolling release (one whose tag moves, such as `beta`).
#
# Usage: publish-rolling-release.sh <channel> <title> <notes> <file>...
#
# The new release is uploaded in full as a draft before the old one is touched,
# so a failed build or upload leaves the old release up. Every step is retried,
# because GitHub's API returns the odd 5xx.
#
# Needs GH_TOKEN and GITHUB_REPOSITORY (owner/name). The tag is created from
# the branch named after the channel.
set -euo pipefail

CHANNEL="$1" TITLE="$2" NOTES="$3"
shift 3
FILES=("$@")
API="repos/$GITHUB_REPOSITORY"
STAGING="$CHANNEL-next"
RETRY_DELAY="${RETRY_DELAY:-5}"

# `set -e` is off inside a retried function, so those chain with `&&`/`||`.
retry() {
    local attempt delay="$RETRY_DELAY"
    for attempt in 1 2 3 4 5; do
        "$@" && return 0
        echo "$1: attempt $attempt of 5 failed" >&2
        [ "$attempt" = 5 ] || sleep "$delay"
        delay=$((delay * 2))
    done
    return 1
}

# The ids of the releases, drafts included, with tag name $1.
release_ids() {
    gh api "$API/releases?per_page=100" --jq ".[] | select(.tag_name == \"$1\") | .id"
}

# Delete the releases with tag name $1, except the one with id $2.
delete_releases() {
    local ids id
    ids=$(release_ids "$1") || return 1
    for id in $ids; do
        [ "$id" = "${2:-}" ] || gh api -X DELETE "$API/releases/$id" || return 1
    done
}

# Publishing reuses an existing tag, so the old one has to go first.
delete_tag() {
    local ref
    ref=$(gh api "$API/git/matching-refs/tags/$CHANNEL" \
        --jq ".[] | select(.ref == \"refs/tags/$CHANNEL\") | .ref") || return 1
    [ -z "$ref" ] || gh api -X DELETE "$API/git/$ref"
}

stage() {
    delete_releases "$STAGING" &&
        gh release create "$STAGING" --draft --prerelease --target "$CHANNEL" \
            --title "$TITLE" --notes "$NOTES" "${FILES[@]}"
}

find_staged() {
    STAGED_ID=$(release_ids "$STAGING") && [ -n "$STAGED_ID" ]
}

swap() {
    delete_releases "$CHANNEL" "$STAGED_ID" && delete_tag &&
        gh api -X PATCH "$API/releases/$STAGED_ID" --jq .html_url \
            -f tag_name="$CHANNEL" -f target_commitish="$CHANNEL" -F draft=false
}

retry stage
retry find_staged
retry swap
