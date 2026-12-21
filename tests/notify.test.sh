#!/usr/bin/env bash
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
field() { p "[.attachments[0].blocks[] | select(.type == \"section\") | .fields[].text | select(startswith(\"*$1*\"))][0] // \"\" | sub(\"^\\\\*[^*]+\\\\*\\n\"; \"\")"; }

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
        GITHUB_SHA=a1b2c3d4e5f6 GITHUB_REF_NAME=main GITHUB_ACTOR=nmigueles GITHUB_JOB=deploy_api \
        GITHUB_EVENT_PATH="$work/event.json" RUNNER_NAME=runner-7 GH_TOKEN=token \
        "$@" bash "$script" > "$work/log" 2>&1
    status=$?
}

push='{"head_commit":{"message":"fix(helpdesk): retry <search> & reload\n\nbody"}}'

notify "$push"
check "success: exit 0" 0 "$status"
check "success: headline" '*Production Deploy* succeeded in <https://github.com/meetlara/chat-service|chat-service>' "$(p .text)"
check "success: green" "#1D9E75" "$(p '.attachments[0].color')"
check "success: no @here" false "$(p '.text | contains("<!here>")')"
check "commit subject, first line, escaped" 'fix(helpdesk): retry &lt;search&gt; &amp; reload' "$(p '.attachments[0].blocks[0].elements[0].text')"
check "environment from workflow file" prd "$(field Environment)"
# shellcheck disable=SC2016 # backticks are Slack markup
check "branch with commit link" 'main · <https://github.com/meetlara/chat-service/commit/a1b2c3d4e5f6|`a1b2c3d`>' "$(field Branch)"
check "job falls back to the job id" deploy_api "$(field Job)"
check "no duration without the API" "" "$(field Duration)"
check "triggered by" '<https://github.com/nmigueles|nmigueles>' "$(field 'Triggered by')"
check "View logs opens the run attempt" https://github.com/meetlara/chat-service/actions/runs/42/attempts/2 "$(p '.attachments[0].blocks[-1].elements[0].url')"
check "View logs is primary on success" primary "$(p '.attachments[0].blocks[-1].elements[0].style')"
check "View commit" https://github.com/meetlara/chat-service/commit/a1b2c3d4e5f6 "$(p '.attachments[0].blocks[-1].elements[1].url')"
check "no channel override by default" null "$(p .channel)"

notify "$push" INPUT_STATUS=Failure INPUT_SLACK_CHANNEL=deploy INPUT_SLACK_USERNAME=Github
check "failure: @here in prd" '<!here> *Production Deploy* failed in <https://github.com/meetlara/chat-service|chat-service>' "$(p .text)"
check "failure: red" "#E24B4A" "$(p '.attachments[0].color')"
check "failure: View logs is danger" danger "$(p '.attachments[0].blocks[-1].elements[0].style')"
check "channel override" deploy "$(p .channel)"
check "username override" Github "$(p .username)"

notify "$push" INPUT_STATUS=failure GITHUB_WORKFLOW_REF="o/r/.github/workflows/stg-deploy-main.yml@refs/heads/main"
check "failure in stg: no @here" false "$(p '.text | contains("<!here>")')"
check "environment stg" stg "$(field Environment)"

notify "$push" INPUT_STATUS=failure GITHUB_WORKFLOW_REF="o/r/.github/workflows/prd-deploy-preprod-api.yml@refs/heads/main"
check "preprod wins over prd prefix" preprod "$(field Environment)"
check "failure in preprod: no @here" false "$(p '.text | contains("<!here>")')"

notify "$push" INPUT_STATUS=failure GITHUB_WORKFLOW_REF="o/r/.github/workflows/deploy.yml@refs/heads/main"
check "unknown environment: field omitted" "" "$(field Environment)"
check "unknown environment keeps @here" true "$(p '.text | contains("<!here>")')"

notify "$push" INPUT_STATUS=failure INPUT_ENVIRONMENT=stg
check "environment input wins" stg "$(field Environment)"

notify "$push" INPUT_STATUS= JOB_STATUS=cancelled
check "empty status falls back to job.status" "#EF9F27" "$(p '.attachments[0].color')"
check "cancelled headline" '*Production Deploy* was cancelled in <https://github.com/meetlara/chat-service|chat-service>' "$(p .text)"

notify "$push" INPUT_STATUS=started
check "started" '*Production Deploy* started in <https://github.com/meetlara/chat-service|chat-service>' "$(p .text)"

notify '{"pull_request":{"number":12,"title":"Add retries","head":{"sha":"ffff0000aaaa"}}}'
check "PR: title as subject" '#12 Add retries' "$(p '.attachments[0].blocks[0].elements[0].text')"
check "PR: head sha" https://github.com/meetlara/chat-service/commit/ffff0000aaaa "$(p '.attachments[0].blocks[-1].elements[1].url')"

notify '{"issue":{"number":7,"title":"Deploy me","pull_request":{}},"comment":{"body":"run stg"}}'
check "comment on PR: PR title" '#7 Deploy me' "$(p '.attachments[0].blocks[0].elements[0].text')"

notify '{}'
check "no subject: no context block" section "$(p '.attachments[0].blocks[0].type')"

started="$(date -u -v-252S +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d '-252 seconds' +%Y-%m-%dT%H:%M:%SZ)"
printf '{"jobs":[{"name":"Done","runner_name":"runner-7","status":"completed","started_at":"2020-01-01T00:00:00Z"},{"name":"Deploy API","runner_name":"runner-7","status":"in_progress","started_at":"%s"}]}' "$started" > "$work/jobs.json"
notify "$push"
check "job name from the API" "Deploy API" "$(field Job)"
duration="$(field Duration)"
[[ "$duration" =~ ^4m\ 1[23]s$ ]] && duration=ok
check "duration from the API" ok "$duration"
rm -f "$work/jobs.json"

rm -f "$work/count"
notify "$push" INPUT_SLACK_WEBHOOK_URL="$base/hook/503"
check "Slack 5xx: still exit 0" 0 "$status"
check "Slack 5xx: retried" 4 "$(cat "$work/count")"
check "Slack 5xx: warning" true "$(grep -q '::warning::slack-action: Slack rejected' "$work/log" && echo true || echo false)"

notify "$push" INPUT_SLACK_WEBHOOK_URL="$base/hook/400"
check "Slack 400: exit 0" 0 "$status"
check "webhook never printed" false "$(grep -q "$base" "$work/log" && echo true || echo false)"

notify "$push" INPUT_SLACK_WEBHOOK_URL=
check "missing webhook: exit 0" 0 "$status"
check "missing webhook: nothing sent" "" "$(p .text)"
check "missing webhook: warning" true "$(grep -q 'missing Slack webhook URL' "$work/log" && echo true || echo false)"

echo
if [[ $failures -gt 0 ]]; then
    echo "$failures tests failed"
    exit 1
fi
echo "All tests passed"
