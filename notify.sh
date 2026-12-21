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
repo_url="${GITHUB_SERVER_URL:-https://github.com}/$repo_full"
run_url="$repo_url/actions/runs/${GITHUB_RUN_ID:-0}"
[[ -n "${GITHUB_RUN_ATTEMPT:-}" ]] && run_url="$run_url/attempts/$GITHUB_RUN_ATTEMPT"

# Environment: explicit input, otherwise the workflow file name (prd-*, stg-*, *preprod*).
workflow_file="${GITHUB_WORKFLOW_REF:-}"
workflow_file="${workflow_file%@*}"
workflow_file="${workflow_file##*/}"

environment="${INPUT_ENVIRONMENT:-}"
if [[ -z "$environment" ]]; then
    case "$workflow_file" in
        *preprod*) environment=preprod ;;
        prd-* | prod-*) environment=prd ;;
        stg-*) environment=stg ;;
    esac
fi

# What was deployed: the "ref" input of a manual run, else the PR branch, else the workflow's ref.
event_file="${GITHUB_EVENT_PATH:-/dev/null}"
[[ -s "$event_file" ]] || event_file=/dev/null
event() { jq -r "$1 // empty" "$event_file" 2>/dev/null || true; }
input_ref="$(event .inputs.ref)"
ref="${input_ref:-${GITHUB_HEAD_REF:-${GITHUB_REF_NAME:-}}}"
sha="$(event .pull_request.head.sha)"
sha="${sha:-${GITHUB_SHA:-}}"
if [[ -n "$input_ref" && "$input_ref" != "${GITHUB_REF_NAME:-}" ]]; then
    # GITHUB_SHA is the commit of the workflow's branch, not of the "ref" input: read it from the checkout.
    sha="$(git -C "${GITHUB_WORKSPACE:-/nonexistent}" rev-parse HEAD 2>/dev/null || true)"
fi

api() {
    [[ -n "${GH_TOKEN:-}" ]] || return 1
    curl -fsS --max-time 5 --retry 2 --retry-max-time 10 -H "Authorization: Bearer $GH_TOKEN" -H "Accept: application/vnd.github+json" \
        "${GITHUB_API_URL:-https://api.github.com}/repos/$repo_full/$1" 2>/dev/null
}

# The PR it comes from: the one of the event, else the one that merged this commit (or is open for this
# branch). Best effort: needs "pull-requests: read" on the token.
pr_number="$(event '.pull_request.number // (.issue | select(.pull_request) | .number)')"
if [[ -n "$pr_number" ]]; then
    branch="${GITHUB_HEAD_REF:-}"
    [[ -n "$branch" ]] || branch="$(api "pulls/$pr_number" | jq -r '.head.ref // empty' 2>/dev/null || true)"
elif [[ -n "$sha" ]]; then
    pr="$(api "commits/$sha/pulls" | jq -r --arg sha "$sha" --arg ref "$ref" '
        first((.[] | select(.merged_at != null and .merge_commit_sha == $sha)),
              (.[] | select(.state == "open" and .head.ref == $ref))) | "\(.number) \(.head.ref)"' 2>/dev/null || true)"
    pr_number="${pr%% *}"
    branch="${pr#* }"
fi

# Job name and duration from the API, best effort: needs "actions: read" on the token.
job_name="${GITHUB_JOB:-}"
duration=""
steps="[]"
failed_step=""
fetch_job() {
    local jobs
    job=""
    jobs="$(api "actions/runs/$GITHUB_RUN_ID/attempts/${GITHUB_RUN_ATTEMPT:-1}/jobs?per_page=100")" || return 1
    job="$(jq -c --arg runner "$RUNNER_NAME" \
        '[.jobs[] | select(.runner_name == $runner and .status == "in_progress")] | if length == 1 then .[0] else empty end' <<< "$jobs" 2>/dev/null || true)"
    [[ -n "$job" ]] || return 0
    job_name="$(jq -r '.name' <<< "$job")"
    steps="$(jq -c '[.steps[]? | select(.conclusion != "skipped") | {name, conclusion}]' <<< "$job" 2>/dev/null || echo '[]')"
    failed_step="$(jq -r 'first(.[] | select(.conclusion == "failure") | .name) // ""' <<< "$steps")"
    duration="$(jq -r '
        (now - (.started_at | sub("\\.[0-9]+"; "") | fromdateiso8601)) | floor
        | if . >= 3600 then "\(. / 3600 | floor)h \(. % 3600 / 60 | floor)m"
          elif . >= 60 then "\(. / 60 | floor)m \(. % 60)s"
          else "\(.)s" end' <<< "$job" 2>/dev/null || true)"
}
if [[ -n "${GITHUB_RUN_ID:-}" && -n "${RUNNER_NAME:-}" ]]; then
    # GitHub records jobs and step results a few seconds late: wait for a job that has just started,
    # and on a failure for the failed step. Without access to the API there is nothing to wait for.
    for attempt in 1 2 3 4; do
        fetch_job || break
        [[ -z "$job" || ("$status" == "failure" && -z "$failed_step") ]] || break
        [[ "$attempt" == 4 ]] || sleep "${SLACK_ACTION_RETRY_DELAY:-3}"
    done
fi

# What the job does: a release (and which parts), a database migration or repair, or anything else.
scan="$(jq -r --arg job "$job_name" \
    '[$job] + [.[].name | select(test("deploy|lambda|migrat|repair"; "i")) | select(test("report"; "i") | not)] | join("\n")' \
    <<< "$steps" | tr '[:upper:]' '[:lower:]')"
parts="${INPUT_DEPLOYED:-}"
kind=generic
if [[ -n "$parts" ]]; then
    kind=release
elif [[ "$scan" == *repair* ]]; then
    kind=repair
elif [[ "$scan" == *migrat* ]]; then
    kind=migration
else
    found=()
    [[ "$scan" == *api* || "$scan" == *service* ]] && found+=("Service")
    [[ "$scan" == *worker* ]] && found+=("Worker")
    [[ "$scan" == *lambda* ]] && found+=("Lambdas")
    if [[ ${#found[@]} -gt 0 ]]; then
        parts="$(printf '%s + ' "${found[@]}")"
        parts="${parts% + }"
        kind=release
    elif [[ "$workflow_file" == *deploy* ]]; then
        kind=release
    fi
fi

case "$status" in
    success) color="#1D9E75" ;;
    failure) color="#E24B4A" ;;
    cancelled) color="#EF9F27" ;;
    *) color="#888780" ;;
esac

mention=""
if [[ "$status" == "failure" && "$environment" != "stg" && "$environment" != "preprod" ]]; then
    mention="<!here> "
fi

payload="$(jq -n \
    --arg status "$status" --arg kind "$kind" --arg parts "$parts" --arg mention "$mention" \
    --arg workflow "$workflow" --arg repo_name "$repo_name" --arg repo_url "$repo_url" \
    --arg color "$color" --arg environment "$environment" --arg ref "$ref" --arg sha "$sha" \
    --arg pr "$pr_number" --arg branch "${branch:-}" --arg run_url "$run_url" \
    --arg failed_step "$failed_step" --arg duration "$duration" \
    --arg actor "${GITHUB_TRIGGERING_ACTOR:-${GITHUB_ACTOR:-}}" \
    --arg channel "${INPUT_SLACK_CHANNEL:-}" --arg username "${INPUT_SLACK_USERNAME:-}" '
    def esc: gsub("&"; "&amp;") | gsub("<"; "&lt;") | gsub(">"; "&gt;");
    # Slack wraps attachments at about 600px: keep long branch names in one line.
    def code: if . == "" then empty else "`\(if length > 50 then .[0:49] + "…" else . end | esc)`" end;
    def button($text; $url): {type: "button", text: {type: "plain_text", text: $text}, url: $url};
    ({success: "succeeded", started: "started", failure: "failed", cancelled: "cancelled"}[$status]
        // "finished with status \(if $status == "" then "unknown" else $status | esc end)") as $result
    | (if $kind == "generic" then "*\($workflow | esc)* \($result)"
       elif $status == "success" or $status == "started" then
          {release: "release started", migration: "database migrated", repair: "database repaired"}[$kind]
       else "\({release: "release", migration: "database migration", repair: "database repair"}[$kind]) \($result)"
       end) as $what
    | (if $environment == "" then "" else " on *\($environment | esc)*" end) as $on
    | "*<\($repo_url)|\($repo_name | esc)>* \($what)\($on)" as $title
    | (if $pr != "" then [($branch | code), "(#\($pr))"]
       elif $sha != "" and ($sha | startswith($ref)) then [($sha[0:7] | code)]
       else [($ref | code), (if $sha == "" then empty else "(`\($sha[0:7])`)" end)]
       end | join(" ")) as $source
    | ([$parts, (if $status == "cancelled" and $actor != "" then "started by \($actor)" else $actor end), $duration]
        | map(select(. != "") | esc) | join(" · ")) as $details
    | ([(if $status == "failure" then (if $failed_step == "" then empty else "Failed at \($failed_step | esc)" end)
         else $title end), $source] | map(select(. != "")) | join("\n")) as $body
    | (if $channel != "" then {channel: $channel} else {} end)
    + (if $username != "" then {username: $username} else {} end)
    # Slack only notifies @here from "text", so failures have their title there, above the color bar.
    + (if $status == "failure" then {text: "\($mention)\($title)"} else {} end)
    + {attachments: [{
        color: $color,
        fallback: "\($repo_name) \($what)\($on)" | gsub("\\*"; "") | gsub("&lt;"; "<") | gsub("&gt;"; ">") | gsub("&amp;"; "&"),
        blocks: (
            (if $body == "" then [] else [{type: "section", text: {type: "mrkdwn", text: $body}}] end)
            + (if $details == "" then [] else [{type: "context", elements: [{type: "mrkdwn", text: $details}]}] end)
            + [{type: "actions", elements: [
                button("View logs"; $run_url) + (if $status == "failure" then {style: "danger"} else {} end),
                (if $pr != "" then button("View PR"; "\($repo_url)/pull/\($pr)")
                 elif $sha != "" then button("View commit"; "\($repo_url)/commit/\($sha)")
                 else empty end)
            ]}]
        )
    }]}')"

if ! response="$(curl -sS --fail-with-body --max-time 10 --retry 3 --retry-max-time 30 \
    -H 'Content-Type: application/json' --data-binary @- "$WEBHOOK" <<< "$payload" 2>&1)"; then
    warn "Slack rejected the notification: ${response:0:300}"
fi
exit 0
