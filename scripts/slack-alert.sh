#!/usr/bin/env bash
#
# Post a one-line alert to the Slack #alerts channel.
#
# Usage:  slack-alert.sh "message text"      (or pipe the message on stdin)
#
# How it gets there: this publishes to the SNS topic `buildenv-alerts`, and AWS
# Chatbot posts the topic to #alerts (common-infrastructure
# license/alerts_buildenv.tf). In GitHub Actions it signs in by itself with the
# job's OIDC token, as a role that can do nothing but publish there.
#
# Why not a Slack webhook, which would be one curl: a webhook URL is a stored
# secret that anyone holding it can post with until it is rotated by hand. Why
# the sign-in is in here and not an aws-actions step in each workflow: four
# workflows alert, one of them already holds credentials of another role
# (scout-autofix.yml, Bedrock), and an alert must not depend on, or replace,
# the job's own credentials. A caller only needs `permissions: id-token: write`.
#
# Outside GitHub Actions it is a NO-OP, so running a script by hand does not
# page the channel. SLACK_ALERT_LOCAL=1 sends with your own AWS credentials
# (common account, 637423319757): `make slack-test`.
#
# The message supports Slack mrkdwn: <https://url|label>, *bold*, `code`.
# JSON escaping is handled here via jq; callers pass plain text.
#
# Contract: NEVER fails the caller (always exits 0). Alerting is best-effort
# egress: an outage must not red a security watch whose GitHub issue + labels
# remain the durable record. Delivery failures surface as ::warning in the
# Actions log.
set -uo pipefail

region="us-west-2"
topic_arn="arn:aws:sns:us-west-2:637423319757:buildenv-alerts"
role_arn="arn:aws:iam::637423319757:role/github-actions-buildenv-alerts"

msg="${1:-}"
if [ -z "$msg" ] && [ ! -t 0 ]; then
  msg="$(cat)"
fi
if [ -z "$msg" ]; then
  echo "::warning::slack-alert.sh called with an empty message; nothing sent" >&2
  exit 0
fi

not_sent() {
  echo "::warning::slack-alert.sh: $1; alert not delivered. Message was: ${msg}" >&2
  exit 0
}

if [ -z "${GITHUB_ACTIONS:-}" ] && [ "${SLACK_ALERT_LOCAL:-}" != 1 ]; then
  echo "slack-alert: not in GitHub Actions; skipping. Message was: ${msg}"
  exit 0
fi

tmp="$(mktemp -d)" || not_sent "no temporary directory"
trap 'rm -rf "$tmp"' EXIT

# Chatbot's custom notification format; it posts nothing for other JSON or for
# plain text. It also drops a description over 8,000 characters, so cut it.
jq -cn --arg text "$msg" \
  '{version: "1.0", source: "custom", content: {textType: "client-markdown", description: $text[0:7900]}}' \
  > "$tmp/message.json" || not_sent "failed to build the JSON message"

aws_env=()
if [ -n "${GITHUB_ACTIONS:-}" ]; then
  if [ -z "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ] || [ -z "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}" ]; then
    not_sent "no OIDC token (the job needs permissions id-token: write)"
  fi
  curl -sfS --max-time 10 --retry 2 \
    -H "Authorization: Bearer ${ACTIONS_ID_TOKEN_REQUEST_TOKEN}" \
    "${ACTIONS_ID_TOKEN_REQUEST_URL}&audience=sts.amazonaws.com" |
    jq -erj .value > "$tmp/token" || not_sent "could not get a GitHub OIDC token"
  # The AWS CLI trades the token file for the role by itself, but only when no
  # other credentials come first, so drop the job's own for this one command.
  aws_env=(
    -u AWS_ACCESS_KEY_ID -u AWS_SECRET_ACCESS_KEY -u AWS_SESSION_TOKEN
    -u AWS_PROFILE -u AWS_DEFAULT_PROFILE
    "AWS_WEB_IDENTITY_TOKEN_FILE=$tmp/token"
    "AWS_ROLE_ARN=$role_arn"
    "AWS_ROLE_SESSION_NAME=buildenv-${GITHUB_RUN_ID:-alert}"
  )
fi

if env ${aws_env[@]+"${aws_env[@]}"} aws sns publish --region "$region" --topic-arn "$topic_arn" \
  --message "file://$tmp/message.json" --cli-connect-timeout 10 --cli-read-timeout 10 > /dev/null; then
  echo "slack-alert: sent"
else
  not_sent "publishing to SNS failed"
fi
exit 0
