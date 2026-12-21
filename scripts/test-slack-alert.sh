#!/usr/bin/env bash
# Unit tests for scripts/slack-alert.sh with a fake curl and aws; no network.
#
# Why: the script never fails its caller, so a broken one looks the same as a
# quiet day. These tests are the only thing that goes red.
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"
cat > "$work/bin/curl" <<'F'
#!/usr/bin/env bash
[ -n "${FAKE_CURL_FAIL:-}" ] && exit 22
echo '{"value":"tok.en.jwt"}'
F
cat > "$work/bin/aws" <<'F'
#!/usr/bin/env bash
{
  echo "args=$*"
  echo "key=${AWS_ACCESS_KEY_ID:-none} role=${AWS_ROLE_ARN:-none}"
  [ -n "${AWS_WEB_IDENTITY_TOKEN_FILE:-}" ] && echo "token=$(cat "$AWS_WEB_IDENTITY_TOKEN_FILE")"
  while [ $# -gt 0 ]; do [ "$1" = --message ] && cat "${2#file://}"; shift; done
} > "$FAKE_OUT"
exit "${FAKE_AWS_RC:-0}"
F
chmod +x "$work/bin/"*

fails=0
# run <env assignments...> -- <message>: runs the script in a clean environment;
# leaves its output in $out, its exit code in $rc and aws's record in $sent.
run() {
  local envs=()
  while [ "$1" != -- ]; do envs+=("$1"); shift; done
  shift
  rm -f "$work/sent"
  out="$(env -i PATH="$work/bin:$PATH" FAKE_OUT="$work/sent" ${envs[@]+"${envs[@]}"} bash "$here/slack-alert.sh" "$1" 2>&1 < /dev/null)"
  rc=$?
  sent="$(cat "$work/sent" 2> /dev/null)"
}
# check <name> <text> <wanted substring>; every case must also exit 0.
check() {
  if [ "$rc" -eq 0 ] && [[ "$2" == *"$3"* ]]; then echo "ok   $1"; else
    echo "FAIL $1 (rc=$rc): want '$3' in: $2"; fails=$((fails + 1))
  fi
}
ci=(GITHUB_ACTIONS=true ACTIONS_ID_TOKEN_REQUEST_URL=https://x/?a=b ACTIONS_ID_TOKEN_REQUEST_TOKEN=t)

run "${ci[@]}" AWS_ACCESS_KEY_ID=bedrock -- 'a "quoted" <https://u|label>'
check "sends in CI" "$out" "slack-alert: sent"
check "to the topic" "$sent" "arn:aws:sns:us-west-2:637423319757:buildenv-alerts"
check "with its own role, not the job's credentials" "$sent" "key=none role=arn:aws:iam::637423319757:role/github-actions-buildenv-alerts"
check "with the job's OIDC token" "$sent" "token=tok.en.jwt"
check "escaped, in Chatbot's format" "$sent" '{"version":"1.0","source":"custom","content":{"textType":"client-markdown","description":"a \"quoted\" <https://u|label>"}}'

run "${ci[@]}" -- "$(printf 'x%.0s' $(seq 9000))"
len="$(tail -n1 <<< "$sent" | jq '.content.description | length')"
check "cuts a long message" "$len" 7900

run "${ci[@]}" FAKE_AWS_RC=1 -- hello
check "a failed publish warns" "$out" "::warning::slack-alert.sh: publishing to SNS failed"
run "${ci[@]}" FAKE_CURL_FAIL=1 -- hello
check "a failed token request warns" "$out" "::warning::slack-alert.sh: could not get a GitHub OIDC token"
run GITHUB_ACTIONS=true -- hello
check "a missing permission warns" "$out" "id-token: write"
run -- hello
check "outside CI it skips" "$out$sent" "skipping. Message was: hello"
run SLACK_ALERT_LOCAL=1 AWS_ACCESS_KEY_ID=mine -- hello
check "a local test uses your credentials" "$sent" "key=mine role=none"
run "${ci[@]}" -- ""
check "an empty message warns" "$out" "empty message"

# Every workflow that alerts needs id-token: write, or its alerts are lost with
# only a warning in a log.
for wf in $(grep -lE 'slack-alert\.sh|scout-drift-(sla|recovery)\.cjs|publish-recovery\.cjs' "$here"/../.github/workflows/*.yml); do
  if grep -qE '^ *id-token: write' "$wf"; then echo "ok   $(basename "$wf") has id-token: write"; else
    echo "FAIL $(basename "$wf") alerts without id-token: write"; fails=$((fails + 1))
  fi
done

[ "$fails" -eq 0 ] || { echo "$fails failed"; exit 1; }
