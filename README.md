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
      - uses: meetlara/slack-action@v1
        if: always()
        with:
          slack_webhook_url: ${{ secrets.SLACK_WEBHOOK_URL }}
```

## The message

One line per job, with **View logs** and **View commit** buttons and a color bar: green on success, amber when cancelled,
red on failure. **View logs** opens the exact run attempt.

```
employee-service release started on stg: Service + Worker from main (3dfac54) by nmigueles in 1m 51s
chat-service database migrated on prd from main (a1b2c3d) by fkmurphy in 42s
employee-service release on stg cancelled: Lambdas from main (3dfac54), started by nmigueles
```

"Release started" is deliberate: the deploy actions hand the new version to ECS and Lambda and do not wait for the rollout.

Failures say which step failed, add the commit message (or PR title), and mention `@here` unless the environment is `stg` or `preprod`:

```
@here chat-service release on prd failed at Deploy Api & Worker to ECS: Service + Worker from main (a1b2c3d) by nmigueles
```

- **What was deployed** (Service, Worker, Lambdas) comes from the job and step names (`api`/`service`, `worker`,
  `lambda`). Jobs or steps with `migrat` or `repair` read as a database migration or repair. Set `deployed` to override.
  Other workflows use their name: "*Build* succeeded".
- **The ref** is the `ref` input of a manual run (with the commit that was checked out), else the PR branch, else the branch or tag of the run.
- **The environment** comes from the workflow file name (`prd-*`, `stg-*`, any name with `preprod`) or the `environment` input.

The job name, steps and duration come from the GitHub API with the workflow token. If the workflow restricts
`permissions`, add `actions: read`; without it the action only sees the job id, and the message has no duration or failed step.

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
