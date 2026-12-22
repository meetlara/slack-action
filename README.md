# Slack Action

Sends the status of a GitHub Actions job to a Slack channel through an
[incoming webhook](https://api.slack.com/messaging/webhooks).

Originally a fork of [craftech-io/slack-action](https://github.com/craftech-io/slack-action). It is now a
[composite action](https://docs.github.com/en/actions/sharing-automations/creating-actions/creating-a-composite-action)
written in bash (`notify.sh`) with no npm dependencies and no `dist/` bundle: there is nothing to audit or rebuild. It only uses
`curl` and `jq`, both preinstalled on GitHub-hosted runners.

## Usage

Put it as the last step of the job, with `if: always()` so it also reports failures:

```yaml
jobs:
  deploy:
    runs-on: ubuntu-latest
    steps:
      # ...
      - uses: meetlara/slack-action@<commit-sha> # main YYYY-MM-DD
        if: always()
        with:
          slack_webhook_url: ${{ secrets.SLACK_WEBHOOK_URL }}
```

## The message

A short message per job, with a color bar: green on success, amber when cancelled, red on failure.

```
employee-service release started on stg
chore/generate-cache-pnpm-install (#516)
Service + Worker · nmigueles · 1m 51s
[View logs] [View PR]
```

"Release started" is deliberate: the deploy actions hand the new version to ECS and Lambda and do not wait for the rollout.

Failures add the step that failed, and mention `@here` unless the environment is `stg` or `preprod`:

```
@here chat-service release failed on prd
Failed at Deploy Api & Worker to ECS
lara-1477-whatsapp-bot-reactions (#2523)
Service + Worker · nmigueles · 4m 12s
[View logs] [View PR]
```

- **The branch** is the one of the PR that merged the deployed commit. Without a PR (a manual run of another branch, a direct
  push) it is the ref and its commit, with **View commit** instead of **View PR**. Only the last PR is shown, even if a deploy
  brings several. Names over 50 characters are cut.
- **What was deployed** (Service, Worker, Lambdas) comes from the job and step names (`api`/`service`, `worker`, `lambda`).
  Jobs or steps with `migrat` or `repair` read as "database migrated" or "database repaired". Set `deployed` to override.
  Other workflows use their name: "Build succeeded".
- **The environment** comes from the workflow file name (`prd-*`, `stg-*`, any name with `preprod`) or the `environment` input.
- **View logs** opens the exact run attempt.

The PR, job steps and duration come from the GitHub API with the workflow token. If the workflow restricts `permissions`, add
`actions: read` and `pull-requests: read`; without them those parts are left out.

A Slack failure never fails the job: the action retries 429 and 5xx responses and then only logs a warning.

## Inputs

| Input | Required | Description |
| ----- | -------- | ----------- |
| `slack_webhook_url` | Yes | The Slack incoming webhook URL. Pass it from a secret. |
| `status` | No | `success`, `failure`, `cancelled` or `started`. Defaults to `${{ job.status }}`. |
| `environment` | No | `prd`, `stg` or `preprod`. Defaults to the workflow file name: `prd-*`, `stg-*`, or any name with `preprod`. |
| `deployed` | No | What the job deploys, e.g. `Service + Worker` or `Lambdas`. Defaults to what the job and step names say. |
| `slack_channel` | No | Overrides the webhook's channel (legacy webhooks only). |
| `slack_username` | No | Overrides the webhook's username (legacy webhooks only). |

## Testing

`bash tests/notify.test.sh` runs `notify.sh` against a local fake webhook and jobs API.

`.github/workflows/test.yml` runs those tests and the action itself on real runners, also against a local fake webhook, so no
message reaches Slack. It checks the `job.status` default after a failing step and a passing one.
