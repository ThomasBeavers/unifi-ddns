#!/usr/bin/env bash
# Unit tests for upstream-sync.sh. Run: bash .github/scripts/upstream-sync.test.sh
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=SCRIPTDIR/upstream-sync.sh
source "$here/upstream-sync.sh" || { echo "FAIL: cannot source upstream-sync.sh"; exit 1; }
set +e # the script under test enables errexit; assertions handle failures here

failures=0
assert_eq() { # name expected actual
	if [[ "$2" == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: expected [$2] got [$3]"; failures=$((failures + 1)); fi
}
assert_contains() { # name needle haystack
	if [[ "$3" == *"$2"* ]]; then echo "ok   $1"; else echo "FAIL $1: [$2] not in output:"; echo "$3"; failures=$((failures + 1)); fi
}

# main lacks the release commit: compare <upstream_sha>...main is behind or diverged
assert_eq missing_release_opens_behind open-pr "$(decide behind none)"
assert_eq missing_release_opens_diverged open-pr "$(decide diverged none)"
assert_eq identical_skips skip:already-in-main "$(decide identical none)"
assert_eq main_ahead_skips skip:already-in-main "$(decide ahead none)"
assert_eq open_pr_skips skip:pr-exists "$(decide behind OPEN)"
assert_eq closed_pr_skips skip:pr-declined "$(decide behind CLOSED)"
assert_eq merged_pr_but_not_in_main_skips skip:pr-exists "$(decide behind MERGED)"

rc=0; ( decide bogus none >/dev/null 2>&1 ) || rc=$?
assert_eq unknown_status_fails 2 "$rc"
rc=0; ( decide behind WEIRD >/dev/null 2>&1 ) || rc=$?
assert_eq unknown_pr_state_fails 2 "$rc"

body="$(pr_body v3.3.1 none failed)"
assert_contains body_reports_failure "Tests: FAILED" "$body"
assert_contains body_release_link "https://github.com/willswire/unifi-ddns/releases/tag/v3.3.1" "$body"

body="$(pr_body v3.4.0 v3.3.1 passed)"
assert_contains body_reports_pass "Tests: passed" "$body"
assert_contains body_compare_link "https://github.com/willswire/unifi-ddns/compare/v3.3.1...v3.4.0" "$body"
assert_contains body_deploy_warning "Merging this PR deploys it to Cloudflare." "$body"

# Stub gh for the API paths. GH_FAIL names a substring of the call that fails.
stub="$(mktemp -d)"; trap 'rm -rf "$stub"' EXIT
cat >"$stub/gh" <<'STUB'
#!/usr/bin/env bash
if [[ -n "${GH_FAIL:-}" && "$*" == *"$GH_FAIL"* ]]; then echo "HTTP 403: rate limited" >&2; exit 1; fi
case "$*" in
*releases/latest*) echo v9 ;;
*"releases?per_page"*) printf 'v9\nv8\n' ;;
*commits/v9*) echo sha9 ;;
*commits/v8*) echo sha8 ;;
*compare/sha9...main*) echo behind ;;
*compare/sha8...main*) echo "${V8_STATUS:-ahead}" ;;
*"pr list"*) echo none ;;
*matching-refs*) ;;
*actions/workflows/release-please.yml*)
	if [[ "$RP_STATE" == 404 ]]; then echo "gh: Not Found (HTTP 404)" >&2; exit 1; fi
	if [[ "$RP_STATE" == 500 ]]; then echo "gh: Server Error (HTTP 500)" >&2; exit 1; fi
	echo "$RP_STATE" ;;
*"workflow disable release-please.yml"*) echo called >"$STUB_DIR/disable-called" ;;
*) echo "stub: unexpected gh $*" >&2; exit 9 ;;
esac
STUB
chmod +x "$stub/gh"
export STUB_DIR="$stub"
export GITHUB_REPOSITORY=owner/fork

assert_eq prev_tag_found v8 "$(PATH="$stub:$PATH" prev_synced_tag)"
rc=0; out="$(GH_FAIL='releases?per_page' PATH="$stub:$PATH" prev_synced_tag 2>/dev/null)" || rc=$?
assert_eq prev_tag_release_list_error_fails "1 []" "$rc [$out]"
rc=0; out="$(V8_STATUS=weird PATH="$stub:$PATH" prev_synced_tag 2>/dev/null)" || rc=$?
assert_eq prev_tag_unknown_compare_fails "1 []" "$rc [$out]"
rc=0; GH_FAIL='releases?per_page' DRY_RUN=1 PATH="$stub:$PATH" bash "$here/upstream-sync.sh" >/dev/null 2>&1 || rc=$?
assert_eq main_fails_when_prev_tag_lookup_fails 1 "$rc"
rc=0; out="$(DRY_RUN=1 PATH="$stub:$PATH" bash "$here/upstream-sync.sh" 2>&1)" || rc=$?
assert_contains main_dry_run_emits_prev_tag "prev_tag=v8" "$out"

# ensure_workflow_disabled: release-please must stay off in this fork.
rp() { # <state> -> "<rc> <stdout> <disable called?>"
	rm -f "$stub/disable-called"
	local out rc=0
	out="$(RP_STATE="$1" PATH="$stub:$PATH" ensure_workflow_disabled release-please.yml 2>/dev/null)" || rc=$?
	echo "$rc $out $([[ -e "$stub/disable-called" ]] && echo called || echo not-called)"
}
assert_eq rp_active_gets_disabled "0 disabled called" "$(rp active)"
assert_eq rp_already_disabled_left_alone "0 already-disabled not-called" "$(rp disabled_manually)"
assert_eq rp_absent_is_fine "0 absent not-called" "$(rp 404)"
assert_eq rp_api_error_fails "1  not-called" "$(rp 500)"
assert_eq rp_unknown_state_fails "1  not-called" "$(rp weird)"

if ((failures)); then echo "$failures failed"; exit 1; fi
echo "all passed"
