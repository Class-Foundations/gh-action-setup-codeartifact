#!/usr/bin/env bash
#
# Configure npm and Python (uv/pip via netrc) to read packages from AWS
# CodeArtifact, using a short-lived authorization token.
#
# Only scoped configuration is written, so public packages keep coming
# straight from registry.npmjs.org and pypi.org:
#   ~/.npmrc  <scope>:registry=<endpoint> lines and one _authToken line
#   ~/.netrc  one "machine <host> login aws password <token>" line
#
# It never writes an unscoped npm registry, always-auth, pip config, a
# yarnrc or a docker login, and never calls `aws codeartifact login`.
#
# Configuration (environment variables; flags win over variables):
#   CODEARTIFACT_DOMAIN            default classedu
#   CODEARTIFACT_DOMAIN_OWNER      default 146358809099
#   CODEARTIFACT_REPOSITORY        default fnds
#   CODEARTIFACT_REGION            default us-east-1 (or --region REGION)
#   CODEARTIFACT_DURATION_SECONDS  default 3600 (900 to 43200)
#   CODEARTIFACT_NPM               default true
#   CODEARTIFACT_NPM_SCOPES        default @class-fnds (comma-separated)
#   CODEARTIFACT_PYTHON            default true
#   CODEARTIFACT_UV_INDEX_NAME     GitHub Actions only: also export
#                                  UV_INDEX_<NAME>_USERNAME/_PASSWORD
#
# AWS credentials come from the environment as usual (CodeBuild project
# role, SSO profile via AWS_PROFILE, or the composite action's OIDC step).
set -euo pipefail
umask 077

usage() {
  sed -n '3,27p' "$0" | sed 's/^# \{0,1\}//'
  echo
  echo "Usage: $0 [--region REGION]"
}

die() {
  echo "setup-codeartifact: error: $*" >&2
  exit 1
}

is_bool() {
  case "$1" in
    true | false) return 0 ;;
    *) return 1 ;;
  esac
}

region_flag=""
while [ $# -gt 0 ]; do
  case "$1" in
    --region)
      [ $# -ge 2 ] || die "--region needs a value"
      region_flag="$2"
      shift 2
      ;;
    --region=*)
      region_flag="${1#--region=}"
      shift
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      die "unknown argument: $1"
      ;;
  esac
done

domain="${CODEARTIFACT_DOMAIN:-classedu}"
owner="${CODEARTIFACT_DOMAIN_OWNER:-146358809099}"
repository="${CODEARTIFACT_REPOSITORY:-fnds}"
region="${region_flag:-${CODEARTIFACT_REGION:-us-east-1}}"
duration="${CODEARTIFACT_DURATION_SECONDS:-3600}"
setup_npm="${CODEARTIFACT_NPM:-true}"
npm_scopes="${CODEARTIFACT_NPM_SCOPES:-@class-fnds}"
setup_python="${CODEARTIFACT_PYTHON:-true}"
uv_index_name="${CODEARTIFACT_UV_INDEX_NAME:-}"

is_bool "$setup_npm" || die "CODEARTIFACT_NPM must be true or false, got '$setup_npm'"
is_bool "$setup_python" || die "CODEARTIFACT_PYTHON must be true or false, got '$setup_python'"
[[ "$duration" =~ ^[0-9]+$ ]] && [ "$duration" -ge 900 ] && [ "$duration" -le 43200 ] ||
  die "CODEARTIFACT_DURATION_SECONDS must be an integer from 900 to 43200, got '$duration'"
[[ "$region" =~ ^[a-z]{2}(-[a-z]+)+-[0-9]+$ ]] || die "invalid region '$region'"
[[ "$owner" =~ ^[0-9]{12}$ ]] || die "CODEARTIFACT_DOMAIN_OWNER must be a 12-digit account ID, got '$owner'"
[[ "$domain" =~ ^[a-z][a-z0-9-]*$ ]] || die "invalid domain '$domain'"
[[ "$repository" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "invalid repository '$repository'"

if [ "$setup_npm" = false ] && [ "$setup_python" = false ]; then
  die "CODEARTIFACT_NPM and CODEARTIFACT_PYTHON are both false; nothing to do"
fi

scopes=()
if [ "$setup_npm" = true ]; then
  IFS=',' read -r -a raw_scopes <<<"$npm_scopes"
  for scope in "${raw_scopes[@]}"; do
    scope="${scope//[[:space:]]/}"
    [ -n "$scope" ] || continue
    [[ "$scope" =~ ^@[a-z0-9][a-z0-9._-]*$ ]] ||
      die "npm scope must look like @name, got '$scope' (an unscoped registry is never written)"
    scopes+=("$scope")
  done
  [ ${#scopes[@]} -gt 0 ] || die "CODEARTIFACT_NPM is true but CODEARTIFACT_NPM_SCOPES is empty"
fi

command -v aws >/dev/null 2>&1 || die "the AWS CLI (v2) is required but 'aws' was not found on PATH"

host="${domain}-${owner}.d.codeartifact.${region}.amazonaws.com"
npm_registry_url="https://${host}/npm/${repository}/"
pypi_index_url="https://${host}/pypi/${repository}/simple/"

# Fetch the token and its expiry into variables; never echo the token.
token_and_expiry="$(aws codeartifact get-authorization-token \
  --domain "$domain" \
  --domain-owner "$owner" \
  --region "$region" \
  --duration-seconds "$duration" \
  --query '[authorizationToken, expiration]' \
  --output text)" || die "aws codeartifact get-authorization-token failed (see the AWS CLI error above)"
read -r token expiration <<<"$token_and_expiry"
unset token_and_expiry
[ -n "${token:-}" ] || die "aws codeartifact get-authorization-token returned no token"

if [ "${GITHUB_ACTIONS:-}" = true ]; then
  echo "::add-mask::${token}"
fi

# Rewrite FILE without the lines for which the awk PROGRAM calls `next`, then
# append NEW_LINES. All other lines are kept as they are. PROGRAM reads its
# parameters from ENVIRON so no value is interpolated into awk source.
rewrite_file() {
  local file="$1" program="$2" new_lines="$3" tmp
  tmp="$(mktemp "${file}.XXXXXX")"
  if [ -f "$file" ]; then
    awk "$program" "$file" >"$tmp"
    # Keep the existing file's mode (GNU, then BSD/macOS stat).
    chmod --reference="$file" "$tmp" 2>/dev/null ||
      chmod "$(stat -f '%Lp' "$file")" "$tmp" 2>/dev/null || true
  fi
  printf '%s\n' "$new_lines" >>"$tmp"
  mv -f "$tmp" "$file"
}

if [ "$setup_npm" = true ]; then
  new_lines=""
  for scope in "${scopes[@]}"; do
    new_lines+="${scope}:registry=${npm_registry_url}"$'\n'
  done
  new_lines+="//${host}/npm/${repository}/:_authToken=${token}"
  # Drop earlier lines for these scopes and for this registry path.
  # shellcheck disable=SC2016
  RW_PREFIX="//${host}/npm/${repository}/:" \
    RW_SCOPES="$(printf '%s:registry=\n' "${scopes[@]}")" \
    rewrite_file "${HOME}/.npmrc" '
      BEGIN { n = split(ENVIRON["RW_SCOPES"], s, "\n") }
      index($0, ENVIRON["RW_PREFIX"]) == 1 { next }
      { for (i = 1; i <= n; i++) if (s[i] != "" && index($0, s[i]) == 1) next; print }' \
    "$new_lines"
fi

if [ "$setup_python" = true ]; then
  # Drop an earlier one-line entry for this host.
  # shellcheck disable=SC2016
  RW_HOST="$host" rewrite_file "${HOME}/.netrc" \
    '$1 == "machine" && $2 == ENVIRON["RW_HOST"] { next } { print }' \
    "machine ${host} login aws password ${token}"
fi

if [ -n "$uv_index_name" ]; then
  if [ -n "${GITHUB_ENV:-}" ]; then
    env_name="$(printf '%s' "$uv_index_name" | tr '[:lower:]' '[:upper:]' | tr -c 'A-Z0-9\n' '_')"
    {
      echo "UV_INDEX_${env_name}_USERNAME=aws"
      echo "UV_INDEX_${env_name}_PASSWORD=${token}"
    } >>"$GITHUB_ENV"
  else
    echo "setup-codeartifact: CODEARTIFACT_UV_INDEX_NAME is only used in GitHub Actions; ~/.netrc covers uv elsewhere" >&2
  fi
fi

if [ -n "${GITHUB_OUTPUT:-}" ]; then
  {
    echo "registry-host=${host}"
    echo "npm-registry-url=${npm_registry_url}"
    echo "pypi-index-url=${pypi_index_url}"
    echo "token-expiration=${expiration}"
  } >>"$GITHUB_OUTPUT"
fi

unset token
echo "CodeArtifact ${domain}/${repository} configured"
echo "  registry host:    ${host}"
[ "$setup_npm" = true ] && echo "  npm registry:     ${npm_registry_url} (scopes: ${scopes[*]})"
[ "$setup_python" = true ] && echo "  PyPI index:       ${pypi_index_url} (credentials in ~/.netrc)"
echo "  token expires:    ${expiration}"
