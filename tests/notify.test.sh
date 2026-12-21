#!/usr/bin/env bash
# shellcheck disable=SC2016 # backticks in single quotes are Slack markup
# Tests for notify.sh against a local fake webhook and jobs API.
# Run: bash tests/notify.test.sh
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
script="$here/../notify.sh"
work="$(mktemp -d "${TMPDIR:-/tmp}/slack-test.XXXXXX")" || exit 1
python3 "$here/fake_server.py" "$work" > "$work/port" &
server_pid=$!
disown "$server_pid" 2>/dev/null || true
trap 'kill $server_pid 2>/dev/null; rm -rf "$work"' EXIT
for _ in $(seq 50); do [[ -s "$work/port" ]] && break; sleep 0.1; done
port="$(cat "$work/port")"
base="http://127.0.0.1:$port"
failures=0

check() { # check <description> <expected> <actual>
    if [[ "$2" == "$3" ]]; then
        echo "ok   $1"
    else
        echo "FAIL $1: expected '$2', got '$3'"
        failures=$((failures + 1))
    fi
}
p() { jq -r "$1" "$work/payload.json" 2>/dev/null; }
buttons() { p '[.attachments[0].blocks[-1].elements[] | "\(.text.text) \(.url)"] | join(", ")'; }
line() { p .text; }
jobs() { # jobs <job name> <step:conclusion>...  (plus a finished job on the same runner, which must be ignored)
    local name="$1"; shift
    local steps="" s started
    for s in "$@"; do steps+="{\"name\":\"${s%:*}\",\"conclusion\":\"${s##*:}\"},"; done
    started="$(date -u -v-252S +%Y-%m-%dT%H:%M:%S.000Z 2>/dev/null || date -u -d '-252 seconds' +%Y-%m-%dT%H:%M:%S.000Z)"
    printf '{"jobs":[{"name":"Done","runner_name":"runner-7","status":"completed","started_at":"2020-01-01T00:00:00Z","steps":[]},{"name":"%s","runner_name":"runner-7","status":"in_progress","started_at":"%s","steps":[%s]}]}' \
        "$name" "$started" "${steps%,}" > "$work/jobs.json"
}

# notify <event json> [VAR=value ...]
notify() {
    local event="$1"; shift
    rm -f "$work/payload.json"
    printf '%s' "$event" > "$work/event.json"
    env -i PATH="$PATH" HOME="${HOME:-/tmp}" \
        INPUT_SLACK_WEBHOOK_URL="$base/hook/200" INPUT_STATUS=success \
        GITHUB_REPOSITORY=meetlara/chat-service GITHUB_WORKFLOW="Production Deploy" \
        GITHUB_WORKFLOW_REF="meetlara/chat-service/.github/workflows/prd-deploy-api.yml@refs/heads/main" \
        GITHUB_SERVER_URL=https://github.com GITHUB_API_URL="$base" GITHUB_RUN_ID=42 GITHUB_RUN_ATTEMPT=2 \
        GITHUB_SHA=a1b2c3d4e5f6 GITHUB_REF_NAME=main GITHUB_ACTOR=nmigueles GITHUB_JOB=deploy \
        GITHUB_EVENT_PATH="$work/event.json" RUNNER_NAME=runner-7 GH_TOKEN=token SLACK_ACTION_RETRY_DELAY=0 \
        "$@" bash "$script" > "$work/log" 2>&1
    status=$?
}

R='*<https://github.com/meetlara/chat-service|chat-service>*'
SRC='from `main` (`a1b2c3d`)'
BY='by <https://github.com/nmigueles|nmigueles>'
push='{"head_commit":{"message":"fix(helpdesk): retry <search> & reload\n\nbody"}}'
dur() { sed -E 's/ in 4m 1[23]s$/ in 4m 12s/'; } # the clock may tick during the run

# Without the jobs API: a release (from the workflow file name), no parts, no duration.
notify "$push"
check "success: exit 0" 0 "$status"
check "success: release, env from file" "$R release started on *prd* $SRC $BY" "$(line)"
check "success: green" "#1D9E75" "$(p '.attachments[0].color')"
check "success: no @here" false "$(p '.text | contains("<!here>")')"
check "success: only the buttons in the attachment, no subject" actions "$(p '[.attachments[0].blocks[].type] | join(",")')"
check "success: buttons" "View logs https://github.com/meetlara/chat-service/actions/runs/42/attempts/2, View commit https://github.com/meetlara/chat-service/commit/a1b2c3d4e5f6" "$(buttons)"
check "success: plain fallback" "chat-service release started on prd from main (a1b2c3d) by nmigueles" "$(p '.attachments[0].fallback')"
check "no channel override by default" null "$(p .channel)"

# With the jobs API: parts, duration and the failed step.
jobs "Deploy API & Worker to STG ECS" "Check out the repo:success" "Deploy Api & Worker to ECS:success" "Report the deployment to Visma SDOP:success"
notify "$push"
check "parts from job and steps, duration" "$R release started on *prd*: Service + Worker $SRC $BY in 4m 12s" "$(line | dur)"
jobs "Push docker lambda image" "Deploy lambda:success"
notify "$push"
check "lambdas" "$R release started on *prd*: Lambdas $SRC $BY in 4m 12s" "$(line | dur)"
jobs "Deploy PRD to ECS" "Log deployment start:success" "Deploy Api & Worker to ECS:failure" "Report the deployment to Visma SDOP:skipped"
notify "$push" INPUT_STATUS=failure
check "failure: @here, failed step, parts" "<!here> $R release on *prd* failed at _Deploy Api &amp; Worker to ECS_: Service + Worker $SRC $BY" "$(p .text)"
check "failure: red" "#E24B4A" "$(p '.attachments[0].color')"
check "failure: commit subject, first line, escaped" 'fix(helpdesk): retry &lt;search&gt; &amp; reload' "$(p '.attachments[0].blocks[0].elements[0].text')"
check "failure: View logs opens the run attempt" https://github.com/meetlara/chat-service/actions/runs/42/attempts/2 "$(p '.attachments[0].blocks[-1].elements[0].url')"
check "failure: both buttons" "View logs, View commit" "$(p '[.attachments[0].blocks[-1].elements[].text.text] | join(", ")')"
check "failure: View logs is danger" danger "$(p '.attachments[0].blocks[-1].elements[0].style')"
jobs "Make PRD DB migrations" "Run migrations:success"
notify "$push" GITHUB_WORKFLOW_REF="meetlara/chat-service/.github/workflows/prd-migrate-db.yml@refs/heads/main"
check "migration" "$R database migrated on *prd* $SRC $BY in 4m 12s" "$(line | dur)"
notify "$push" INPUT_STATUS=failure GITHUB_WORKFLOW_REF="meetlara/chat-service/.github/workflows/prd-migrate-db.yml@refs/heads/main"
check "migration failure" "<!here> $R database migration on *prd* failed $SRC $BY" "$(p .text)"
jobs "Make PRD DB repair" "Run repair:success"
notify "$push"
check "repair" "$R database repaired on *prd* $SRC $BY in 4m 12s" "$(line | dur)"
rm -f "$work/jobs.json"

notify "$push" INPUT_DEPLOYED="Service"
check "deployed input wins" "$R release started on *prd*: Service $SRC $BY" "$(line)"
notify "$push" INPUT_STATUS=cancelled
check "cancelled" "$R release on *prd* cancelled $SRC, started by <https://github.com/nmigueles|nmigueles>" "$(line)"
check "cancelled: amber" "#EF9F27" "$(p '.attachments[0].color')"
notify "$push" GITHUB_JOB=deploy_api
check "parts from the job id without the API" true "$(line | grep -qF '*prd*: Service from' && echo true || echo false)"
notify "$push" GITHUB_TRIGGERING_ACTOR=fkmurphy
check "re-run: credits who re-ran it" true "$(line | grep -qF 'by <https://github.com/fkmurphy|fkmurphy>' && echo true || echo false)"
notify "$push" INPUT_STATUS=bogus
check "unknown status" "$R release on *prd* finished with status bogus $SRC $BY" "$(line)"
notify "$push" INPUT_STATUS= JOB_STATUS=Failure
check "empty status falls back to job.status" "#E24B4A" "$(p '.attachments[0].color')"

notify "$push" INPUT_STATUS=failure GITHUB_WORKFLOW_REF="meetlara/chat-service/.github/workflows/stg-deploy-main.yml@refs/heads/main"
check "stg failure: no @here" false "$(p '.text | contains("<!here>")')"
check "stg in the line" true "$(p '.text | contains("on *stg*")')"
notify "$push" INPUT_STATUS=failure GITHUB_WORKFLOW_REF="meetlara/x/.github/workflows/prd-deploy-preprod-api.yml@refs/heads/main"
check "preprod failure: no @here" false "$(p '.text | contains("<!here>")')"
notify "$push" INPUT_STATUS=failure GITHUB_WORKFLOW_REF="meetlara/x/.github/workflows/build.yml@refs/heads/main"
check "not a deploy, unknown env: workflow name and @here" "<!here> $R *Production Deploy* failed $SRC $BY" "$(p .text)"
notify "$push" INPUT_STATUS=success GITHUB_WORKFLOW_REF="meetlara/x/.github/workflows/build.yml@refs/heads/main"
check "not a deploy: success" "$R *Production Deploy* succeeded $SRC $BY" "$(line)"
notify "$push" INPUT_ENVIRONMENT=stg INPUT_STATUS=failure
check "environment input wins" false "$(p '.text | contains("<!here>")')"

git init -q "$work/repo"
tree="$(git -C "$work/repo" write-tree)"
deployed="$(GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t git -C "$work/repo" commit-tree "$tree" -m x)"
git -C "$work/repo" update-ref HEAD "$deployed"
manual='{"inputs":{"ref":"release/1.2"}}'
notify "$manual" GITHUB_REF_NAME=chore/x GITHUB_WORKSPACE="$work/repo"
check "manual run: ref input and its checked-out commit" true "$(line | grep -qF "from \`release/1.2\` (\`${deployed:0:7}\`) by" && echo true || echo false)"
check "manual run: View commit opens the deployed commit" "https://github.com/meetlara/chat-service/commit/$deployed" "$(p '.attachments[0].blocks[-1].elements[1].url')"
notify "$manual" GITHUB_REF_NAME=chore/x
check "manual run without a checkout: no wrong commit" true "$(line | grep -qF 'from `release/1.2` by' && echo true || echo false)"
check "manual run without a checkout: only View logs" 1 "$(p '.attachments[0].blocks[-1].elements | length')"
notify '{"pull_request":{"number":12,"title":"Add retries","head":{"sha":"ffff0000aaaa"}}}' INPUT_STATUS=failure GITHUB_HEAD_REF=feat/retries GITHUB_REF_NAME=12/merge
check "PR: head branch and sha" true "$(p .text | grep -qF 'from `feat/retries` (`ffff000`)' && echo true || echo false)"
check "PR: title as subject" '#12 Add retries' "$(p '.attachments[0].blocks[0].elements[0].text')"
notify '{"issue":{"number":7,"title":"Deploy me","pull_request":{}}}' INPUT_STATUS=failure
check "comment on PR: PR title" '#7 Deploy me' "$(p '.attachments[0].blocks[0].elements[0].text')"
notify '{}' INPUT_STATUS=failure
check "no subject: only the button" actions "$(p '.attachments[0].blocks[0].type')"
notify "$push" INPUT_SLACK_CHANNEL=deploy INPUT_SLACK_USERNAME=Github
check "channel override" deploy "$(p .channel)"
check "username override" Github "$(p .username)"

rm -f "$work/count"
notify "$push" INPUT_SLACK_WEBHOOK_URL="$base/hook/503"
check "503: still exit 0" 0 "$status"
check "503: retried" 4 "$(cat "$work/count")"
check "503: warning" true "$(grep -q '::warning::slack-action: Slack rejected' "$work/log" && echo true || echo false)"
rm -f "$work/count"
notify "$push" INPUT_SLACK_WEBHOOK_URL="$base/hook/400"
check "400: exit 0" 0 "$status"
check "400: webhook not printed" false "$(grep -q "$base" "$work/log" && echo true || echo false)"
notify "$push" INPUT_SLACK_WEBHOOK_URL=
check "no webhook: exit 0" 0 "$status"
check "no webhook: nothing sent" "" "$(p .text)"
check "no webhook: warning" true "$(grep -q 'missing Slack webhook URL' "$work/log" && echo true || echo false)"

echo
if [[ $failures -gt 0 ]]; then
    echo "$failures tests failed"
    exit 1
fi
echo "All tests passed"
