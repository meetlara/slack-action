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

- Headline: workflow, result and repository. Failures mention `@here`, except in `stg` and `preprod`.
- The commit message, or the PR title for pull request and PR comment events.
- Environment, branch and commit, job name, duration and who triggered it.
- **View logs** opens the run (the exact attempt); **View commit** opens the commit.
- Color: green on success, red on failure, amber when cancelled.

The job name and the duration come from the GitHub API with the workflow token. If the workflow restricts `permissions`, add
`actions: read`; without it the message shows the job id and no duration.

A Slack failure never fails the job: the action retries 429 and 5xx responses and then only logs a warning.

## Inputs

| Input | Required | Description |
| ----- | -------- | ----------- |
| `slack_webhook_url` | Yes | The Slack incoming webhook URL. Pass it from a secret. |
| `status` | No | `success`, `failure`, `cancelled` or `started`. Defaults to `${{ job.status }}`. |
| `environment` | No | `prd`, `stg` or `preprod`. Defaults to the workflow file name: `prd-*`, `stg-*`, or any name with `preprod`. |
| `slack_channel` | No | Overrides the webhook's channel (legacy webhooks only). |
| `slack_username` | No | Overrides the webhook's username (legacy webhooks only). |

## Testing

`bash tests/notify.test.sh` runs `notify.sh` against a local fake webhook and jobs API.

`.github/workflows/test.yml` runs those tests and the action itself on real runners, also against a local fake webhook, so no
message reaches Slack. It checks the `job.status` default after a failing step and a passing one.
