# zodl-inc/actions

Shared GitHub Actions of zodl-inc.

## aws-secrets

Reads a repository's GitHub Actions secrets and variables from AWS and exports
them as environment variables for the next steps of the job. Secrets are
masked in logs.

Values live in AWS, one place per repo, managed in
[zodl-inc/github-config](https://github.com/zodl-inc/github-config) (private):

| | Secrets (Secrets Manager) | Variables (SSM Parameter Store) |
|---|---|---|
| repo | `/github/<repo>/actions` (JSON), or `/github/<repo>/<NAME>` for `per_secret` repos | `/github/<repo>/<NAME>` |
| environment | `/github/<repo>/env/<env>` (JSON) | `/github/<repo>/env/<env>/<NAME>` |
| org | `/github/_org/<NAME>` | `/github/_org/<NAME>` |

The action assumes the repo's role `github-ci/<repo>` (or
`github-ci/<repo>--<env>` for an environment) with the job's OIDC token.
Those roles can only read their own repo's values and the org values visible
to the repo. The AWS credentials stay inside the action and are not exported
to later steps.

### Getting access

zodl-inc developers: the full runbook (AWS secrets user, setting values,
migrating workflows) is in zodl-inc/github-config
[`docs/developer-secrets.md`](https://github.com/zodl-inc/github-config/blob/main/docs/developer-secrets.md).
To set secret values for your repos, ask **@y4ssi** for an AWS secrets user.

### Usage

```yaml
jobs:
  build:
    runs-on: ubuntu-latest
    permissions:
      contents: read
      id-token: write          # required
    steps:
      - uses: zodl-inc/actions/aws-secrets@v1
        with:
          secrets: |
            ZODL_QA
            KEYSTORE=UPLOAD_KEYSTORE_BASE_64_SOLANA
          vars: |
            AWS_REGION
      - run: ./build.sh        # uses $ZODL_QA, $KEYSTORE, $AWS_REGION
```

Environment secrets (the job must run in that environment, which is what
protects them):

```yaml
  release:
    environment: Deployment
    permissions:
      id-token: write
    steps:
      - uses: zodl-inc/actions/aws-secrets@v1
        with:
          environment: Deployment
          secrets: GOOGLE_PLAY_PUBLISHER_API_KEY
```

| Input | Meaning |
|---|---|
| `secrets` | One per line: `NAME`, or `ENV_NAME=NAME`. Looked up in the environment, then the repo, then the org. |
| `vars` | Same syntax, for variables. |
| `optional` | Names from `secrets` or `vars` (the exported name) that may be absent, one per line. |
| `exact-values` | `true`: keep trailing newlines (byte for byte). Default `false`. |
| `environment` | The job's environment, for environment secrets. |
| `aws-region` | Default `us-east-1`. |

The step fails if a name is not found or not readable, listing which.

### Optional values

A name listed in `optional` (and in `secrets` or `vars`) may be absent. It is
looked up only where the role reads values as a whole:

- an optional **secret** in the job's own container: the environment's
  (`/github/<repo>/env/<env>`) when `environment` is set, else the repo's
  (`/github/<repo>/actions`). Per-secret and org secrets cannot be optional;
- an optional **variable** in the repo's and the environment's variables
  (the environment's wins). Org variables cannot be optional.

It is absent only when that place was read and has no value for it (no key,
`null` or `""`), or the container does not exist (never set). It is then
exported as an empty variable and the step prints a notice naming it.
Anything else fails the step, naming the place and the AWS error code:

- AccessDenied (for example a container the role cannot read),
- throttling that persists after the AWS CLI retries, a network error, any
  other AWS error,
- an answer that is not the expected JSON, a container that is not exactly
  one JSON object, a value that is not a string, a binary secret.

```yaml
      - uses: zodl-inc/actions/aws-secrets@v1
        with:
          environment: release
          secrets: |
            API_KEY
            NEW_KEY
          optional: NEW_KEY        # empty until it is set
```

Required names are looked up in the environment, then the repo, then the
org. A place the role is not granted answers AccessDenied and is skipped
(the roles are granted only the places that exist); any other failure at a
place stops the lookup, so a lower place never replaces a higher one that
could not be read. A required name found nowhere fails the step.

Names must be letters, digits and `_`, not starting with a digit. Trailing
newlines are removed from every value, as before (so a value of newlines
only counts as empty); with `exact-values: true` every byte is kept.
Multi-line values are fine; a value holding a NUL byte fails the step. Every
line of a secret is masked before anything else is written; no value is ever
printed.

An optional secret's container must exist (github-config creates it with
the environment or repo): a container that was never created answers
AccessDenied, which fails. A container whose value is exactly empty counts
as holding no values (the notice says so); anything else in it must be
exactly one JSON object, so whitespace or newlines only fail.

### Migrating a workflow

1. Add `id-token: write` to the job's permissions.
2. Add the step before the first step that needs the values.
3. Replace `${{ secrets.NAME }}` with `${{ env.NAME }}` (or `$NAME` in shell)
   and `${{ vars.NAME }}` likewise.

GitHub keeps receiving every secret and variable from github-config while
workflows move over, so a repo can migrate one workflow at a time.

### Notes

- Needs `aws`, `jq`, `curl`, `openssl` on the runner (present on GitHub-hosted
  runners).
- Fork pull requests get no OIDC token, so they cannot read anything. Do not
  call this from `pull_request_target` workflows that run fork code.
- Adding or changing a value: see github-config `README.md`
  (`scripts/secret-set.py`).

### Versions

Use `@v1`. Tags `v*` cannot be moved or deleted except by repository admins,
who move `v1` to each compatible release.
