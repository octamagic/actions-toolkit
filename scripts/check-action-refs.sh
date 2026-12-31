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
# Usage: scripts/check-action-refs.sh        (needs `gh` authenticated for refs that are commit SHAs)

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

# Prints `found`, `absent` or `error`.
#
# Asks git rather than the API: an organization with an IP allow list, such as aquasecurity,
# refuses API calls that carry a token from a runner, even for its public repos. Anonymous git
# reads still work, just as they do when the runner downloads the action.
resolve() {
  local owner_repo="$1" ref="$2" attempt status
  # A full commit SHA has no ref to list, so it needs the API.
  if [ "${#ref}" -eq 40 ]; then
    if gh api "repos/${owner_repo}/commits/${ref}" > /dev/null; then echo found; else echo error; fi
    return
  fi
  for attempt in 1 2 3; do
    status=0
    GIT_TERMINAL_PROMPT=0 git -c credential.helper= ls-remote --exit-code \
      "https://github.com/${owner_repo}.git" "refs/tags/${ref}" "refs/heads/${ref}" > /dev/null || status=$?
    case "$status" in
      0) echo found; return ;;
      2) echo absent; return ;; # git's own code for "the repo answered, and has no such ref"
    esac
    [ "$attempt" -eq 3 ] || sleep "$(( attempt * ${RETRY_SECONDS:-3} ))"
  done
  echo error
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
      echo "::error title=Could not check action ref::Looking up ${use} failed; the reason is in the log above. The ref itself may be fine."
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
