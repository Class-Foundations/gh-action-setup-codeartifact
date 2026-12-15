#!/usr/bin/env bats
# shellcheck disable=SC2030,SC2031

load "test_helper/bats-support/load"
load "test_helper/bats-assert/load"

SCRIPT="$BATS_TEST_DIRNAME/../setup.sh"
TOKEN="stub-token-Zk9xQ2"
HOST="classedu-146358809099.d.codeartifact.us-east-1.amazonaws.com"

# Octal permission bits of each file, one per line (GNU stat, then BSD stat).
file_modes() {
  stat -c '%a' "$@" 2>/dev/null || stat -f '%Lp' "$@"
}

setup() {
  TEST_TMP="$(mktemp -d)"
  export HOME="$TEST_TMP/home"
  mkdir -p "$HOME" "$TEST_TMP/bin"
  # Stub aws: records its arguments and prints a fixed token and expiry.
  cat >"$TEST_TMP/bin/aws" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$TEST_TMP/aws.log"
printf '%s\t%s\n' "$TOKEN" "2026-12-14T15:00:00+00:00"
STUB
  chmod +x "$TEST_TMP/bin/aws"
  export PATH="$TEST_TMP/bin:$PATH"
  unset GITHUB_ACTIONS GITHUB_ENV GITHUB_OUTPUT
  for v in $(compgen -e | grep '^CODEARTIFACT_' || true); do unset "$v"; done
}

teardown() {
  rm -rf "$TEST_TMP"
}

@test "defaults write scoped npm lines and a netrc entry" {
  run "$SCRIPT"
  assert_success

  run cat "$HOME/.npmrc"
  assert_output - <<OUT
@class-fnds:registry=https://$HOST/npm/fnds/
//$HOST/npm/fnds/:_authToken=$TOKEN
OUT

  run cat "$HOME/.netrc"
  assert_output "machine $HOST login aws password $TOKEN"
}

@test "files are created private (mode 600)" {
  run "$SCRIPT"
  assert_success
  run file_modes "$HOME/.npmrc" "$HOME/.netrc"
  assert_output - <<OUT
600
600
OUT
}

@test "token is requested with the configured domain, owner, region and duration" {
  CODEARTIFACT_DURATION_SECONDS=900 run "$SCRIPT"
  assert_success
  run cat "$TEST_TMP/aws.log"
  assert_output --partial "codeartifact get-authorization-token --domain classedu --domain-owner 146358809099 --region us-east-1 --duration-seconds 900"
}

@test "never writes an unscoped registry, always-auth, pip, yarn or docker config" {
  CODEARTIFACT_NPM_SCOPES="@class-fnds,@other" run "$SCRIPT"
  assert_success

  run grep -E '^registry=|always-auth' "$HOME/.npmrc"
  assert_failure
  run find "$HOME" -name 'pip.conf' -o -name 'pip.ini' -o -name '.yarnrc*' -o -name 'config.json' -o -name '.pypirc'
  assert_output ""
  run ls -A "$HOME"
  assert_output - <<OUT
.netrc
.npmrc
OUT
  run cat "$TEST_TMP/aws.log"
  refute_output --partial "login"
}

@test "an unscoped npm scope is rejected" {
  CODEARTIFACT_NPM_SCOPES="registry" run "$SCRIPT"
  assert_failure
  assert_output --partial "npm scope must look like @name"
  [ ! -e "$HOME/.npmrc" ]
}

@test "multiple scopes each get a registry line and share one auth line" {
  CODEARTIFACT_NPM_SCOPES=" @class-fnds , @acme" run "$SCRIPT"
  assert_success
  run cat "$HOME/.npmrc"
  assert_output - <<OUT
@class-fnds:registry=https://$HOST/npm/fnds/
@acme:registry=https://$HOST/npm/fnds/
//$HOST/npm/fnds/:_authToken=$TOKEN
OUT
}

@test "CODEARTIFACT_NPM=false skips npm" {
  CODEARTIFACT_NPM=false run "$SCRIPT"
  assert_success
  [ ! -e "$HOME/.npmrc" ]
  [ -f "$HOME/.netrc" ]
}

@test "CODEARTIFACT_PYTHON=false skips netrc" {
  CODEARTIFACT_PYTHON=false run "$SCRIPT"
  assert_success
  [ -f "$HOME/.npmrc" ]
  [ ! -e "$HOME/.netrc" ]
}

@test "both switches false is an error" {
  CODEARTIFACT_NPM=false CODEARTIFACT_PYTHON=false run "$SCRIPT"
  assert_failure
  assert_output --partial "nothing to do"
}

@test "invalid switch values and durations are rejected" {
  CODEARTIFACT_NPM=yes run "$SCRIPT"
  assert_failure
  CODEARTIFACT_DURATION_SECONDS=60 run "$SCRIPT"
  assert_failure
  CODEARTIFACT_DURATION_SECONDS=43201 run "$SCRIPT"
  assert_failure
  [ ! -e "$TEST_TMP/aws.log" ]
}

@test "unrelated lines survive a run and a re-run" {
  cat >"$HOME/.npmrc" <<IN
registry=https://registry.npmjs.org/
@other:registry=https://npm.example.com/
//npm.example.com/:_authToken=keep-me
@class-fnds:registry=https://old.example.com/
IN
  cat >"$HOME/.netrc" <<IN
machine github.com login me password keep-me
machine $HOST login aws password old-token
IN
  chmod 640 "$HOME/.npmrc"

  run "$SCRIPT"
  assert_success
  run "$SCRIPT"
  assert_success

  run cat "$HOME/.npmrc"
  assert_output - <<OUT
registry=https://registry.npmjs.org/
@other:registry=https://npm.example.com/
//npm.example.com/:_authToken=keep-me
@class-fnds:registry=https://$HOST/npm/fnds/
//$HOST/npm/fnds/:_authToken=$TOKEN
OUT
  run cat "$HOME/.netrc"
  assert_output - <<OUT
machine github.com login me password keep-me
machine $HOST login aws password $TOKEN
OUT
  run file_modes "$HOME/.npmrc"
  assert_output "640"
}

@test "a missing aws binary fails with a clear message" {
  PATH="/usr/bin:/bin"
  if command -v aws >/dev/null; then skip "aws is installed system-wide"; fi
  run "$SCRIPT"
  assert_failure
  assert_output --partial "AWS CLI (v2) is required"
}

@test "a failing aws call fails the script" {
  printf '#!/usr/bin/env bash\necho "An error occurred (AccessDeniedException)" >&2\nexit 254\n' >"$TEST_TMP/bin/aws"
  run "$SCRIPT"
  assert_failure
  assert_output --partial "get-authorization-token failed"
  [ ! -e "$HOME/.npmrc" ]
}

@test "the region flag wins over CODEARTIFACT_REGION" {
  CODEARTIFACT_REGION=eu-west-1 run "$SCRIPT" --region us-east-1
  assert_success
  run cat "$TEST_TMP/aws.log"
  assert_output --partial "--region us-east-1"
  run grep -c "us-east-1" "$HOME/.netrc"
  assert_output "1"

  CODEARTIFACT_REGION=eu-west-1 run "$SCRIPT"
  assert_success
  run cat "$HOME/.netrc"
  assert_output --partial "classedu-146358809099.d.codeartifact.eu-west-1.amazonaws.com"
}

@test "the token never appears in stdout or stderr" {
  export GITHUB_OUTPUT="$TEST_TMP/output"
  run "$SCRIPT"
  assert_success
  refute_output --partial "$TOKEN"
  run cat "$GITHUB_OUTPUT"
  refute_output --partial "$TOKEN"
}

@test "in GitHub Actions the token is masked first and outputs are written" {
  export GITHUB_ACTIONS=true GITHUB_OUTPUT="$TEST_TMP/output"
  run "$SCRIPT"
  assert_success
  assert_line --index 0 "::add-mask::$TOKEN"
  # The mask line is the only place the token appears.
  [ "$(grep -c "$TOKEN" <<<"$output")" -eq 1 ]

  run cat "$GITHUB_OUTPUT"
  assert_output - <<OUT
registry-host=$HOST
npm-registry-url=https://$HOST/npm/fnds/
pypi-index-url=https://$HOST/pypi/fnds/simple/
token-expiration=2026-12-14T15:00:00+00:00
OUT
}

@test "uv index name exports uv credentials to GITHUB_ENV" {
  export GITHUB_ACTIONS=true GITHUB_ENV="$TEST_TMP/env" CODEARTIFACT_UV_INDEX_NAME=class-fnds
  run "$SCRIPT"
  assert_success
  run cat "$GITHUB_ENV"
  assert_output - <<OUT
UV_INDEX_CLASS_FNDS_USERNAME=aws
UV_INDEX_CLASS_FNDS_PASSWORD=$TOKEN
OUT
}
