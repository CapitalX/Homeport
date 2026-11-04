#!/bin/bash
# "CI ok", the one check the next ruleset requires: passes only when every job succeeded. On a tag push, where only the
# privacy sweep runs, test and shellcheck may be skipped; anywhere else a skip fails it, like a failure, a cancel or a
# job that never started (an empty result). A pull request from anyone but the writers fails it outright. The writers
# list must match the job conditions in ci.yml (test_ci_ok.py checks that).
set -uo pipefail
WRITERS=(xtech-agent CapitalX "forge-xtech[bot]")
EVENT=${EVENT-} REF_TYPE=${REF_TYPE-} AUTHOR=${AUTHOR-}
TEST=${TEST-} SWEEP=${SWEEP-} SHELLCHECK=${SHELLCHECK-}
echo "event=$EVENT ref_type=$REF_TYPE test=$TEST sweep=$SWEEP shellcheck=$SHELLCHECK"
fail=0
if [[ $EVENT == pull_request ]]; then
  ok=0
  for w in "${WRITERS[@]}"; do [[ $AUTHOR == "$w" ]] && ok=1; done
  ((ok)) || { echo "::error::pull requests from other accounts don't run on the self-hosted runner"; fail=1; }
fi
[[ $SWEEP == success ]] || { echo "::error::privacy sweep: ${SWEEP:-no result}"; fail=1; }
for job in "test=$TEST" "shellcheck=$SHELLCHECK"; do
  name=${job%%=*} result=${job#*=}
  [[ $REF_TYPE == tag && $result == skipped ]] && continue
  [[ $result == success ]] || { echo "::error::$name: ${result:-no result}"; fail=1; }
done
exit "$fail"
