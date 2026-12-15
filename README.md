# gh-action-setup-codeartifact

Configures npm and Python (uv and pip) to install Class Foundations packages from AWS CodeArtifact (domain `classedu`, repository `fnds`, account 146358809099, us-east-1). It replaces [gh-action-setup-artifactory](https://github.com/Class-Foundations/gh-action-setup-artifactory) for Class-Foundations repos (Jira [PD-10217](https://classedu.atlassian.net/browse/PD-10217)).

It gets a short-lived CodeArtifact token and writes **scoped** configuration only:

| File       | What is written                                                                                     |
| ---------- | --------------------------------------------------------------------------------------------------- |
| `~/.npmrc` | `<scope>:registry=<endpoint>` for each scope (default `@class-fnds`), plus one `_authToken` line      |
| `~/.netrc` | `machine <host> login aws password <token>`, which uv and pip use for any index on that host         |

Only its own lines are replaced on a re-run; every other line in those files is kept. It never writes an unscoped npm `registry=`, `always-auth`, pip `index-url`/`extra-index-url`, a yarnrc or a docker login, and it never runs `aws codeartifact login`. The repository has no upstreams, so public packages must keep coming straight from registry.npmjs.org and pypi.org.

The same `setup.sh` is used by the GitHub Action, in CodeBuild, and locally.

## GitHub Actions

The job needs `id-token: write`. Pin the action by SHA, with the version in a comment, so Dependabot can update it.

```yaml
permissions:
  contents: read
  id-token: write

steps:
  - uses: actions/checkout@v7
  - uses: Class-Foundations/gh-action-setup-codeartifact@<sha> # v1.0.0
    with:
      npm: false # a uv-only repo; use python: false for an npm-only repo
```

The action assumes `github-actions-codeartifact-read` through OIDC with [aws-actions/configure-aws-credentials](https://github.com/aws-actions/configure-aws-credentials) (pinned by SHA). The credentials are passed to the setup step only and are **not** exported to the job, so later steps don't hold pipelines-account credentials. Set `role-to-assume: ''` to use credentials the job already has instead.

| Input              | Default                                                           | Notes                                                                                           |
| ------------------ | ----------------------------------------------------------------- | ----------------------------------------------------------------------------------------------- |
| `role-to-assume`   | `arn:aws:iam::146358809099:role/github-actions-codeartifact-read` | Empty skips OIDC and uses ambient credentials                                                   |
| `aws-region`       | `us-east-1`                                                       | The CodeArtifact region, not the job's region                                                   |
| `domain`           | `classedu`                                                        |                                                                                                 |
| `domain-owner`     | `146358809099`                                                    |                                                                                                 |
| `repository`       | `fnds`                                                            |                                                                                                 |
| `duration-seconds` | `3600`                                                            | Token lifetime, 900 to 43200. Independent of the role session length                            |
| `npm`              | `true`                                                            |                                                                                                 |
| `npm-scopes`       | `@class-fnds`                                                     | Comma-separated                                                                                 |
| `python`           | `true`                                                            |                                                                                                 |
| `uv-index-name`    | empty                                                             | Also exports `UV_INDEX_<NAME>_USERNAME` and `UV_INDEX_<NAME>_PASSWORD`. Not needed: uv reads `~/.netrc` |

Outputs: `registry-host`, `npm-registry-url`, `pypi-index-url` and `token-expiration`. The token is never an output; it is masked in the log.

Fork pull requests get no OIDC token, so the action fails there. Don't work around that with `pull_request_target`.

## CodeBuild

Clone the floating `v1` tag and run the script. It uses the CodeBuild project role; the blade CodeBuild roles in 146358809099 already allow the read actions.

```yaml
env:
  variables:
    CODEARTIFACT_NPM: 'false'
phases:
  install:
    commands:
      - git clone --quiet --depth 1 --branch v1 https://github.com/Class-Foundations/gh-action-setup-codeartifact.git
      - ./gh-action-setup-codeartifact/setup.sh
```

The script is configured by environment variables, and `--region` wins over `CODEARTIFACT_REGION`:

| Variable                        | Default        |
| ------------------------------- | -------------- |
| `CODEARTIFACT_DOMAIN`           | `classedu`     |
| `CODEARTIFACT_DOMAIN_OWNER`     | `146358809099` |
| `CODEARTIFACT_REPOSITORY`       | `fnds`         |
| `CODEARTIFACT_REGION`           | `us-east-1`    |
| `CODEARTIFACT_DURATION_SECONDS` | `3600`         |
| `CODEARTIFACT_NPM`              | `true`         |
| `CODEARTIFACT_NPM_SCOPES`       | `@class-fnds`  |
| `CODEARTIFACT_PYTHON`           | `true`         |
| `CODEARTIFACT_UV_INDEX_NAME`    | empty          |

These names are a contract: the cdk-constructs DeploymentTests and the pipeline-forge buildspecs set them. The clone directory name starts with `gh-action`, which keeps it out of DeploymentTests source assets.

The script needs the AWS CLI v2, which GitHub-hosted runners and the CodeBuild standard images include.

## Local development

```sh
aws sso login --profile collab-pipelines
git clone https://github.com/Class-Foundations/gh-action-setup-codeartifact.git
AWS_PROFILE=collab-pipelines CODEARTIFACT_DURATION_SECONDS=43200 ./gh-action-setup-codeartifact/setup.sh
```

Re-run it when the token expires (at most every 12 hours).

This needs an SSO permission set that allows `codeartifact:GetAuthorizationToken`, `codeartifact:GetRepositoryEndpoint`, `codeartifact:ReadFromRepository` and `sts:GetServiceBearerToken`. The domain and repository policies already admit every account in the Class and ClassEDU organizations.

No engineer-facing role is confirmed to work yet. Even collab-pipelines `PipelineAdmin` lacks `sts:GetServiceBearerToken`, so it can't get a token; admin roles such as `SuperAdmin` can. A read-only SSO role for all engineers is requested from DevOps in COPS-3669. Update the profile name above once it exists.

### npm and CodeArtifact

If `npm ci` stalls on CodeArtifact's S3 redirects, run it with `--no-progress` (or set `progress=false` in the project `.npmrc`).

## Development

```sh
make          # bats unit tests (clones bats-core v1.2.1, bats-support, bats-assert)
shellcheck setup.sh
```

The tests put a stub `aws` on `PATH` and set `HOME` to a temporary directory.

CI (`.github/workflows/cd.yaml`) runs the unit tests on every PR. The `integration` job does a real OIDC install of `@class-fnds/cdk-constructs` and `class-fnds-cdk-constructs` 13.2.4. It runs only when the repository variable `CODEARTIFACT_INTEGRATION` is `true` (set it once the registry is deployed and 13.2.4 is published), and only for pushes and same-repo PRs.

## Releases

Merges to `main` are released by [svu](https://github.com/caarlos0/svu) from conventional commit messages. The CD job creates the GitHub release and moves the floating major tag (`v1`).

- **The first release is seeded by hand.** Before any tag exists, svu would start at v0.x, so the CD job skips the release. Tag `v1.0.0` and `v1` on the first green `main` commit and create the v1.0.0 GitHub release; svu carries on from there.
- **Tag ruleset.** A repository ruleset blocks deleting `v*` tags and updating full-version tags. `v1` is also update-protected, because CodeBuild clones it unpinned; the CD job's identity is a bypass actor so it can still move `v1`.

This repo is public: keep it free of secrets. Account IDs and role names are not secret.

## License

[MIT](LICENSE)
