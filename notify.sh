#!/usr/bin/env bash
# Sends the job status to a Slack incoming webhook. Everything comes in through
# environment variables (see action.yml); nothing from the event is interpolated
# into this script. A Slack failure never fails the job: it only logs a warning.
set -euo pipefail

warn() { echo "::warning::slack-action: $1"; }

WEBHOOK="${INPUT_SLACK_WEBHOOK_URL:-}"
if [[ -z "$WEBHOOK" ]]; then
    warn 'missing Slack webhook URL: set "slack_webhook_url" in the "with" section'
    exit 0
fi

status="${INPUT_STATUS:-${JOB_STATUS:-}}"
status="$(printf '%s' "$status" | tr '[:upper:]' '[:lower:]')"

workflow="${GITHUB_WORKFLOW:-workflow}"
repo_full="${GITHUB_REPOSITORY:?}"
repo_name="${repo_full#*/}"
server="${GITHUB_SERVER_URL:-https://github.com}"
repo_url="$server/$repo_full"
run_url="$repo_url/actions/runs/${GITHUB_RUN_ID:-0}"
[[ -n "${GITHUB_RUN_ATTEMPT:-}" ]] && run_url="$run_url/attempts/$GITHUB_RUN_ATTEMPT"

# Environment: explicit input, otherwise the workflow file name (prd-*, stg-*, *preprod*).
environment="${INPUT_ENVIRONMENT:-}"
if [[ -z "$environment" ]]; then
    workflow_file="${GITHUB_WORKFLOW_REF:-}"
    workflow_file="${workflow_file%@*}"
    workflow_file="${workflow_file##*/}"
    case "$workflow_file" in
        *preprod*) environment=preprod ;;
        prd-* | prod-*) environment=prd ;;
        stg-*) environment=stg ;;
    esac
fi

# Commit message or PR title, and the commit the run is about.
event_file="${GITHUB_EVENT_PATH:-/dev/null}"
[[ -s "$event_file" ]] || event_file=/dev/null
subject="$(jq -r '
    if .pull_request then "#\(.pull_request.number) \(.pull_request.title)"
    elif .issue.pull_request then "#\(.issue.number) \(.issue.title)"
    else (.head_commit.message // .workflow_run.head_commit.message // "")
    end | split("\n")[0] // ""' "$event_file" 2>/dev/null || true)"
sha="$(jq -r '.pull_request.head.sha // empty' "$event_file" 2>/dev/null || true)"
sha="${sha:-${GITHUB_SHA:-}}"
commit_url="$repo_url/commit/$sha"

# Job name and duration from the API, best effort: needs "actions: read" on the token.
job_name="${GITHUB_JOB:-}"
duration=""
if [[ -n "${GH_TOKEN:-}" && -n "${GITHUB_RUN_ID:-}" && -n "${RUNNER_NAME:-}" ]]; then
    jobs_url="${GITHUB_API_URL:-https://api.github.com}/repos/$repo_full/actions/runs/$GITHUB_RUN_ID/attempts/${GITHUB_RUN_ATTEMPT:-1}/jobs?per_page=100"
    if jobs="$(curl -fsS --max-time 5 -H "Authorization: Bearer $GH_TOKEN" -H "Accept: application/vnd.github+json" "$jobs_url" 2>/dev/null)"; then
        job="$(jq -c --arg runner "$RUNNER_NAME" \
            'first(.jobs[] | select(.runner_name == $runner and .status == "in_progress")) // empty' <<< "$jobs" 2>/dev/null || true)"
        if [[ -n "$job" ]]; then
            job_name="$(jq -r '.name' <<< "$job")"
            duration="$(jq -r '
                (now - (.started_at | sub("\\.[0-9]+"; "") | fromdateiso8601)) | floor
                | if . >= 3600 then "\(. / 3600 | floor)h \(. % 3600 / 60 | floor)m"
                  elif . >= 60 then "\(. / 60 | floor)m \(. % 60)s"
                  else "\(.)s" end' <<< "$job" 2>/dev/null || true)"
        fi
    fi
fi

case "$status" in
    success) color="#1D9E75"; verb="succeeded"; button_style="primary" ;;
    failure) color="#E24B4A"; verb="failed"; button_style="danger" ;;
    cancelled) color="#EF9F27"; verb="was cancelled"; button_style="" ;;
    started) color="#C8F1F3"; verb="started"; button_style="" ;;
    *) color="#888780"; verb="finished with status ${status:-unknown}"; button_style="" ;;
esac

# @here only for failures outside stg/preprod (unknown environment keeps the old behaviour).
mention=""
if [[ "$status" == "failure" && "$environment" != "stg" && "$environment" != "preprod" ]]; then
    mention="<!here> "
fi

actor="${GITHUB_ACTOR:-}"
branch="${GITHUB_REF_NAME:-}"

payload="$(jq -n \
    --arg mention "$mention" --arg workflow "$workflow" --arg verb "$verb" \
    --arg repo_name "$repo_name" --arg repo_url "$repo_url" \
    --arg subject "$subject" --arg color "$color" \
    --arg environment "$environment" --arg branch "$branch" \
    --arg sha "$sha" --arg commit_url "$commit_url" --arg run_url "$run_url" \
    --arg job "$job_name" --arg duration "$duration" \
    --arg actor "$actor" --arg server "$server" \
    --arg channel "${INPUT_SLACK_CHANNEL:-}" --arg username "${INPUT_SLACK_USERNAME:-}" \
    --arg button_style "$button_style" '
    def esc: gsub("&"; "&amp;") | gsub("<"; "&lt;") | gsub(">"; "&gt;");
    def field($title; $value): if $value == "" then empty
        else {type: "mrkdwn", text: "*\($title)*\n\($value)"} end;
    ($subject | if length > 150 then .[0:149] + "…" else . end) as $subject
    | {text: "\($mention)*\($workflow | esc)* \($verb) in <\($repo_url)|\($repo_name | esc)>"}
    + (if $channel != "" then {channel: $channel} else {} end)
    + (if $username != "" then {username: $username} else {} end)
    + {attachments: [{
        color: $color,
        fallback: "\($workflow) \($verb) in \($repo_name)",
        blocks: (
            (if $subject != "" then [{type: "context", elements: [{type: "mrkdwn", text: ($subject | esc)}]}] else [] end)
            + [{type: "section", fields: [
                field("Environment"; $environment),
                field("Branch"; (if $branch == "" then "" else "\($branch | esc) · <\($commit_url)|`\($sha[0:7])`>" end)),
                field("Job"; $job | esc),
                field("Duration"; $duration),
                field("Triggered by"; (if $actor == "" then "" else "<\($server)/\($actor)|\($actor)>" end))
            ]}]
            + [{type: "actions", elements: [
                ({type: "button", text: {type: "plain_text", text: "View logs"}, url: $run_url}
                    + (if $button_style == "" then {} else {style: $button_style} end)),
                {type: "button", text: {type: "plain_text", text: "View commit"}, url: $commit_url}
            ]}]
        )
    }]}')"

# Retries 429 and 5xx; the webhook never reaches the logs.
if ! response="$(curl -sS --fail-with-body --max-time 10 --retry 3 --retry-max-time 30 \
    -H 'Content-Type: application/json' --data-binary @- "$WEBHOOK" <<< "$payload" 2>&1)"; then
    warn "Slack rejected the notification: ${response:0:300}"
fi
exit 0
