#!/usr/bin/env bash
# Decide whether the latest upstream release needs a sync PR into this fork,
# and if so create branch upstream/<tag> at the upstream release commit.
#
# Env: UPSTREAM (default willswire/unifi-ddns), GITHUB_REPOSITORY, GH_TOKEN,
#      DRY_RUN=1 to print instead of creating the branch,
#      GITHUB_OUTPUT (set by Actions; stdout when unset).
# Outputs: action=<decision>; on open-pr also tag=, sha=, prev_tag=.
# This file is ours, not upstream's, so it never conflicts with a sync.
set -euo pipefail
shopt -s inherit_errexit

UPSTREAM="${UPSTREAM:-willswire/unifi-ddns}"

# decide <compare_status> <prior_pr_state>
# compare_status: GitHub compare status of <upstream_sha>...main.
# prior_pr_state: none | OPEN | CLOSED | MERGED for a PR whose head is upstream/<tag>.
decide() {
	case "$1" in
	ahead | identical) echo "skip:already-in-main"; return 0 ;;
	behind | diverged) ;;
	*) echo "unknown compare status: $1" >&2; return 2 ;;
	esac
	case "$2" in
	none) echo "open-pr" ;;
	OPEN | MERGED) echo "skip:pr-exists" ;;
	CLOSED) echo "skip:pr-declined" ;;
	*) echo "unknown PR state: $2" >&2; return 2 ;;
	esac
}

# pr_body <tag> <prev_tag|none> <passed|failed>
pr_body() {
	local tag="$1" prev="$2" tests="$3" result
	if [[ "$tests" == passed ]]; then result="Tests: passed"; else result="Tests: FAILED"; fi
	cat <<EOF
Upstream released **$tag**: https://github.com/$UPSTREAM/releases/tag/$tag

$(if [[ "$prev" != none ]]; then echo "Changes since $prev: https://github.com/$UPSTREAM/compare/$prev...$tag"; else echo "First synced release: review the full diff in the Files tab."; fi)

$result (upstream's \`npx vitest run\` on $tag).

Merging this PR deploys it to Cloudflare. Close it without merging to skip this release; it will not be reopened.

_Opened by .github/workflows/upstream-sync.yml_
EOF
}

compare_status() { # <sha>
	gh api "repos/$GITHUB_REPOSITORY/compare/$1...main" --jq .status
}

emit() { # key value
	if [[ -n "${GITHUB_OUTPUT:-}" ]]; then echo "$1=$2" >>"$GITHUB_OUTPUT"; fi
	echo "$1=$2"
}

# Newest upstream release whose commit main already contains, or none.
# Every API call is checked explicitly: a failure inside $(...) or a for-list
# does not trip errexit, and would otherwise read as "none".
prev_synced_tag() {
	local tags t s st
	tags="$(gh api "repos/$UPSTREAM/releases?per_page=20" --jq '.[] | select(.draft == false and .prerelease == false) | .tag_name')" || return 1
	for t in $tags; do
		s="$(gh api "repos/$UPSTREAM/commits/$t" --jq .sha)" || return 1
		st="$(compare_status "$s")" || return 1
		case "$st" in
		ahead | identical) echo "$t"; return 0 ;;
		behind | diverged) ;;
		*) echo "unknown compare status for $t: $st" >&2; return 1 ;;
		esac
	done
	echo none
}

# ensure_workflow_disabled <workflow file>
# Turns a workflow off in this repo if it is on. Prints disabled,
# already-disabled or absent (upstream deleted it); any other API error fails.
# Used for upstream's release-please.yml, which must never run in this fork.
# Its on/off state is a repo setting, not a file, so a fork edit cannot hold it.
ensure_workflow_disabled() {
	local wf="$1" state err
	err="$(mktemp)"
	if ! state="$(gh api "repos/$GITHUB_REPOSITORY/actions/workflows/$wf" --jq .state 2>"$err")"; then
		if grep -q 'HTTP 404' "$err"; then rm -f "$err"; echo absent; return 0; fi
		cat "$err" >&2; rm -f "$err"; return 1
	fi
	rm -f "$err"
	case "$state" in
	active) gh workflow disable "$wf" -R "$GITHUB_REPOSITORY" >&2 || return 1; echo disabled ;;
	disabled_*) echo already-disabled ;;
	*) echo "unknown state for $wf: $state" >&2; return 1 ;;
	esac
}

main() {
	: "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY must be set}"
	local tag sha status prior action
	tag="$(gh api "repos/$UPSTREAM/releases/latest" --jq .tag_name)"
	sha="$(gh api "repos/$UPSTREAM/commits/$tag" --jq .sha)"
	status="$(compare_status "$sha")"
	prior="$(gh pr list -R "$GITHUB_REPOSITORY" --head "upstream/$tag" --state all --json state --jq '.[0].state // "none"')"
	action="$(decide "$status" "$prior")"
	echo "upstream $tag ($sha): compare=$status prior_pr=$prior -> $action"
	emit action "$action"
	[[ "$action" == open-pr ]] || return 0

	emit tag "$tag"
	emit sha "$sha"
	local prev existing
	prev="$(prev_synced_tag)"
	emit prev_tag "$prev"
	existing="$(gh api "repos/$GITHUB_REPOSITORY/git/matching-refs/heads/upstream/$tag" --jq ".[] | select(.ref == \"refs/heads/upstream/$tag\") | .object.sha")"
	if [[ -n "$existing" ]]; then
		# Left by a run that created the branch but failed to open the PR.
		[[ "$existing" == "$sha" ]] || { echo "upstream/$tag exists at $existing, not $sha" >&2; return 1; }
		echo "reusing existing branch upstream/$tag"
	elif [[ "${DRY_RUN:-0}" == 1 ]]; then
		echo "would create refs/heads/upstream/$tag at $sha"
	else
		gh api -X POST "repos/$GITHUB_REPOSITORY/git/refs" -f "ref=refs/heads/upstream/$tag" -f "sha=$sha" --jq .ref
	fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
