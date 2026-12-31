#!/usr/bin/env bash
#
# Verify every third-party `uses: owner/repo@ref` in this repo actually resolves.
#
# Why this exists as its own check: neither actionlint, yamllint, nor the manifest
# validator talks to GitHub, so a pin to a tag that does not exist is completely invisible
# to all three. It only surfaces when the step runs — and for an action that only runs in a
# credentialed deploy job, that means it surfaces in a consumer's production pipeline.
#
# It found `astral-sh/setup-uv@v9` that way: the project publishes `v9.0.0` but stopped
# publishing moving major tags after v7.6, so the conventional `@v9` was a dead reference.
#
# Refs to this repo are skipped — `@v1` legitimately does not exist until the first release.
#
# Usage: scripts/check-action-refs.sh        (needs `gh` authenticated)

set -euo pipefail

SELF_REPO='patrickisgreat/actions-toolkit'

if ! command -v gh > /dev/null 2>&1; then
  echo "::warning::gh is not installed — skipping the action-ref check."
  exit 0
fi

refs="$(grep -rhoE 'uses:[[:space:]]*[A-Za-z0-9_.-]+/[A-Za-z0-9_./-]+@[A-Za-z0-9_.-]+' \
          actions/ .github/workflows/ \
        | awk '{print $2}' \
        | grep -v "^${SELF_REPO}" \
        | sort -u)"

# Prints `found`, `absent` or `error`. Only a 404 (or 422, for a commit) proves that a ref is absent;
# a rate limit or an outage says nothing about it, so those are retried instead.
lookup() {
  local path="$1" attempt output
  for attempt in 1 2 3 4; do
    if output="$(gh api "$path" 2>&1)"; then
      echo found
      return
    fi
    case "$output" in
      *'HTTP 404'* | *'HTTP 422'*) echo absent; return ;;
    esac
    [ "$attempt" -eq 4 ] || sleep "$(( attempt * ${RETRY_SECONDS:-3} ))"
  done
  echo "$output" >&2
  echo error
}

# Looks for a ref as a tag, then a branch, then (for a full SHA, which has no ref) a commit.
resolve() {
  local owner_repo="$1" ref="$2" result
  local -a paths=("git/ref/tags/${ref}" "git/ref/heads/${ref}")
  [ "${#ref}" -ne 40 ] || paths+=("commits/${ref}")
  for path in "${paths[@]}"; do
    result="$(lookup "repos/${owner_repo}/${path}")"
    [ "$result" = absent ] || { echo "$result"; return; }
  done
  echo absent
}

total=0
missing=0
unknown=0

while IFS= read -r use; do
  [ -n "$use" ] || continue
  total=$(( total + 1 ))
  ref="${use##*@}"
  # `owner/repo/sub/path@ref` resolves against `owner/repo`.
  owner_repo="$(printf '%s' "${use%@*}" | cut -d/ -f1,2)"

  case "$(resolve "$owner_repo" "$ref")" in
    found)
      printf '  ok       %s\n' "$use"
      ;;
    absent)
      printf '  MISSING  %s\n' "$use"
      echo "::error title=Unresolvable action ref::${use} does not resolve. Check the project's tags — some stop publishing moving major tags."
      missing=$(( missing + 1 ))
      ;;
    *)
      printf '  UNKNOWN  %s\n' "$use"
      echo "::error title=Could not check action ref::GitHub kept failing while looking up ${use}. The ref may be fine; re-run the job."
      unknown=$(( unknown + 1 ))
      ;;
  esac
done <<< "$refs"

echo
if [ "$missing" -eq 0 ] && [ "$unknown" -eq 0 ]; then
  echo "✅ All ${total} third-party action ref(s) resolve."
  exit 0
fi
echo "❌ ${missing} of ${total} action ref(s) do not resolve, and ${unknown} could not be checked."
exit 1
