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
title() { p '(.text // (.attachments[0].blocks[0].text.text | split("\n")[0]))'; }
source_line() { p '.attachments[0].blocks[0].text.text | split("\n")[-1]'; }
details() { p '.attachments[0].blocks[] | select(.type == "context") | .elements[0].text' | sed 's/4m 1[23]s$/4m 12s/'; } # the clock may tick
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
repo=https://github.com/meetlara/chat-service
logs="View logs $repo/actions/runs/42/attempts/2"
push='{"head_commit":{"message":"fix: x"}}'
wf() { echo "GITHUB_WORKFLOW_REF=meetlara/chat-service/.github/workflows/$1@refs/heads/main"; }

# Without the API: a release (from the workflow file name), no parts, duration or PR.
notify "$push"
check "success: exit 0" 0 "$status"
check "success: title, env from file" "$R release started on *prd*" "$(title)"
check "success: no top-level text" null "$(p .text)"
check "success: green" "#1D9E75" "$(p '.attachments[0].color')"
check "no PR: ref and commit" '`main` (`a1b2c3d`)' "$(source_line)"
check "no PR: View commit" "$logs, View commit $repo/commit/a1b2c3d4e5f6" "$(buttons)"
check "details: only who" nmigueles "$(details)"
check "plain fallback" "chat-service release started on prd" "$(p '.attachments[0].fallback')"
check "no channel override by default" null "$(p .channel)"

# The merged PR, from the commit.
pull() { printf '{"number":%s,"state":"%s","merged_at":%s,"merge_commit_sha":"%s","head":{"ref":"%s"}}' "$@"; }
echo "[$(pull 9 closed '"2026-12-01"' 000000 old/branch),$(pull 516 closed '"2026-12-21"' a1b2c3d4e5f6 lara-1477-reactions)]" > "$work/pulls.json"
notify "$push"
check "merged PR: branch and number" '`lara-1477-reactions` (#516)' "$(source_line)"
check "merged PR: View PR" "$logs, View PR $repo/pull/516" "$(buttons)"
long=nicolasmigueles/lara-1378-mcp-service-annotation-ailaramultiplex-para-no-duplicar
echo "[$(pull 7 closed '"2026-12-21"' a1b2c3d4e5f6 "$long")]" > "$work/pulls.json"
notify "$push"
check "long branch: cut at 50" "\`${long:0:49}…\` (#7)" "$(source_line)"
echo "[$(pull 9 closed '"2026-12-01"' 000000 old/branch)]" > "$work/pulls.json"
notify "$push"
check "a PR that only contains the commit is ignored" '`main` (`a1b2c3d`)' "$(source_line)"
echo "[$(pull 20 open null 000000 feat/x)]" > "$work/pulls.json"
notify "$push" GITHUB_REF_NAME=feat/x
check "open PR of the deployed branch" '`feat/x` (#20)' "$(source_line)"
rm -f "$work/pulls.json"

# With the jobs API: parts, duration and the failed step.
jobs "Deploy API & Worker to STG ECS" "Check out the repo:success" "Deploy Api & Worker to ECS:success" "Report the deployment to Visma SDOP:success"
notify "$push"
check "parts from job and steps, duration" "Service + Worker · nmigueles · 4m 12s" "$(details)"
jobs "Push docker lambda image" "Deploy lambda:success"
notify "$push"
check "lambdas" "Lambdas · nmigueles · 4m 12s" "$(details)"
jobs "Deploy PRD to ECS" "Log deployment start:success" "Deploy Api & Worker to ECS:failure" "Report the deployment to Visma SDOP:skipped"
notify "$push" INPUT_STATUS=failure
check "failure: @here and title" "<!here> $R release failed on *prd*" "$(p .text)"
check "failure: failed step, escaped, and source" $'Failed at Deploy Api &amp; Worker to ECS\n`main` (`a1b2c3d`)' "$(p '.attachments[0].blocks[0].text.text')"
check "failure: details" "Service + Worker · nmigueles · 4m 12s" "$(details)"
check "failure: red" "#E24B4A" "$(p '.attachments[0].color')"
check "failure: View logs is danger" danger "$(p '.attachments[0].blocks[-1].elements[0].style')"
late() { mv "$work/jobs.json" "$work/jobs.json.next"; } # GitHub shows it only from the second request on
jobs "Push docker lambda image" "Deploy lambda:failure"; late
jobs "Push docker lambda image" "Deploy lambda:"
notify "$push" INPUT_STATUS=failure
check "failed step recorded late" "Failed at Deploy lambda" "$(p '.attachments[0].blocks[0].text.text | split("\n")[0]')"
jobs "Push docker lambda image" "Deploy lambda:success"; late
echo '{"jobs":[]}' > "$work/jobs.json"
notify "$push"
check "job recorded late" "Lambdas · nmigueles · 4m 12s" "$(details)"
jobs "Make PRD DB migrations" "Run migrations:success"
notify "$push" "$(wf prd-migrate-db.yml)"
check "migration" "$R database migrated on *prd*" "$(title)"
check "migration: details" "nmigueles · 4m 12s" "$(details)"
notify "$push" INPUT_STATUS=failure "$(wf prd-migrate-db.yml)"
check "migration failure" "<!here> $R database migration failed on *prd*" "$(title)"
check "failure without a failed step: only the source" '`main` (`a1b2c3d`)' "$(p '.attachments[0].blocks[0].text.text')"
jobs "Make PRD DB repair" "Run repair:success"
notify "$push"
check "repair" "$R database repaired on *prd*" "$(title)"
rm -f "$work/jobs.json"

notify "$push" INPUT_DEPLOYED="Service"
check "deployed input wins" "Service · nmigueles" "$(details)"
notify "$push" GITHUB_JOB=deploy_api
check "parts from the job id without the API" "Service · nmigueles" "$(details)"
notify "$push" INPUT_STATUS=cancelled
check "cancelled" "$R release cancelled on *prd*" "$(title)"
check "cancelled: who started it" "started by nmigueles" "$(details)"
check "cancelled: amber" "#EF9F27" "$(p '.attachments[0].color')"
notify "$push" GITHUB_TRIGGERING_ACTOR=fkmurphy
check "re-run: credits who re-ran it" fkmurphy "$(details)"
notify "$push" INPUT_STATUS=bogus
check "unknown status" "$R release finished with status bogus on *prd*" "$(title)"
notify "$push" INPUT_STATUS= JOB_STATUS=Failure
check "empty status falls back to job.status" "#E24B4A" "$(p '.attachments[0].color')"

notify "$push" INPUT_STATUS=failure "$(wf stg-deploy-main.yml)"
check "stg failure: no @here" "$R release failed on *stg*" "$(title)"
notify "$push" INPUT_STATUS=failure "$(wf prd-deploy-preprod-api.yml)"
check "preprod failure: no @here" "$R release failed on *preprod*" "$(title)"
notify "$push" INPUT_ENVIRONMENT=stg INPUT_STATUS=failure
check "environment input wins" "$R release failed on *stg*" "$(title)"
notify "$push" INPUT_STATUS=failure "$(wf build.yml)"
check "not a deploy, unknown env: workflow name and @here" "<!here> $R *Production Deploy* failed" "$(title)"
notify "$push" "$(wf build.yml)" GITHUB_WORKFLOW='Build <a> & b'
check "not a deploy: success, escaped" "$R *Build &lt;a&gt; &amp; b* succeeded" "$(title)"
check "fallback is not escaped" "chat-service Build <a> & b succeeded" "$(p '.attachments[0].fallback')"

git init -q "$work/repo"
tree="$(git -C "$work/repo" write-tree)"
deployed="$(GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t git -C "$work/repo" commit-tree "$tree" -m x)"
git -C "$work/repo" update-ref HEAD "$deployed"
manual='{"inputs":{"ref":"release/1.2"}}'
notify "$manual" GITHUB_REF_NAME=chore/x GITHUB_WORKSPACE="$work/repo"
check "manual run: ref input and its checked-out commit" "\`release/1.2\` (\`${deployed:0:7}\`)" "$(source_line)"
check "manual run: View commit opens the deployed commit" "$logs, View commit $repo/commit/$deployed" "$(buttons)"
notify "{\"inputs\":{\"ref\":\"$deployed\"}}" GITHUB_REF_NAME=chore/x GITHUB_WORKSPACE="$work/repo"
check "manual run of a commit: shown once" "\`${deployed:0:7}\`" "$(source_line)"
notify "$manual" GITHUB_REF_NAME=chore/x
check "manual run without a checkout: no wrong commit" '`release/1.2`' "$(source_line)"
check "manual run without a checkout: only View logs" "$logs" "$(buttons)"

notify '{"pull_request":{"number":12,"head":{"sha":"ffff0000aaaa"}}}' GITHUB_HEAD_REF=feat/retries GITHUB_REF_NAME=12/merge
check "PR event" '`feat/retries` (#12)' "$(source_line)"
echo '{"head":{"ref":"feat/comment"}}' > "$work/pull.json"
notify '{"issue":{"number":7,"pull_request":{}}}'
check "comment on a PR: its branch" '`feat/comment` (#7)' "$(source_line)"
check "comment on a PR: View PR" "$logs, View PR $repo/pull/7" "$(buttons)"
rm -f "$work/pull.json"
notify '{"issue":{"number":7,"pull_request":{}}}'
check "comment on a PR without the API: only the number" '(#7)' "$(source_line)"
notify '{"issue":{"number":7}}'
check "comment on an issue is not a PR" '`main` (`a1b2c3d`)' "$(source_line)"
notify '{}' GH_TOKEN=
check "no event data or token" "$R release started on *prd*" "$(title)"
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
check "no webhook: nothing sent" "" "$(p .)"
check "no webhook: warning" true "$(grep -q 'missing Slack webhook URL' "$work/log" && echo true || echo false)"

echo
if [[ $failures -gt 0 ]]; then
    echo "$failures tests failed"
    exit 1
fi
echo "All tests passed"
