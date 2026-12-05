#!/usr/bin/env bash
# See action.yml. Credentials stay inside this script: the role is assumed
# with the job's OIDC token and never exported to later steps.
#
# Runs on bash 3.2 (macOS): no associative arrays, no namerefs, no mapfile.
# Values never pass through command substitution: they stay in files under a
# private temporary directory. By default trailing newlines are removed, as
# v1 always did; `exact-values: true` keeps every byte.
# The locale is left alone (the AWS CLI inherits it); the name check below
# lists its characters instead of using locale-dependent ranges.
set +x
set -euo pipefail
umask 077

ACCOUNT=907793002116
repo=${GITHUB_REPOSITORY#*/}
env_name=${INPUT_ENVIRONMENT:-}
case "${INPUT_EXACT_VALUES:-false}" in
  true) exact=yes ;;
  false|'') exact=no ;;
  *) echo "::error::exact-values must be true or false"; exit 1 ;;
esac

work=$(mktemp -d "${RUNNER_TEMP:-/tmp}/aws-secrets.XXXXXX")
trap 'rm -rf "$work"' EXIT

trim() { sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' <<<"$1"; }

# A name: letters, digits and _, not starting with a digit. Every name is
# checked before it reaches GITHUB_ENV or a workflow command.
valid_name() {
  case "$1" in
    ''|[0123456789]*) return 1 ;;
    *[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_]*) return 1 ;;
  esac
  return 0
}

# Specs: `NAME` or `ENV_NAME=NAME`, one per line.
secret_specs=(); var_specs=()
exported=" "
n=0
while IFS= read -r spec; do
  n=$((n + 1)); spec=$(trim "$spec"); [ -z "$spec" ] && continue
  if ! valid_name "${spec%%=*}" || ! valid_name "${spec#*=}"; then
    echo "::error::secrets, line $n: expected NAME or ENV_NAME=NAME (letters, digits and _, not starting with a digit)"
    exit 1
  fi
  secret_specs+=("$spec"); exported="$exported${spec%%=*} "
done <<<"${INPUT_SECRETS:-}"
n=0
while IFS= read -r spec; do
  n=$((n + 1)); spec=$(trim "$spec"); [ -z "$spec" ] && continue
  if ! valid_name "${spec%%=*}" || ! valid_name "${spec#*=}"; then
    echo "::error::vars, line $n: expected NAME or ENV_NAME=NAME (letters, digits and _, not starting with a digit)"
    exit 1
  fi
  var_specs+=("$spec"); exported="$exported${spec%%=*} "
done <<<"${INPUT_VARS:-}"

# Optional names: exported names from `secrets` or `vars` that may be absent.
optional=" "
n=0
while IFS= read -r name; do
  n=$((n + 1)); name=$(trim "$name"); [ -z "$name" ] && continue
  if ! valid_name "$name"; then
    echo "::error::optional, line $n: expected a name (letters, digits and _, not starting with a digit)"
    exit 1
  fi
  case "$exported" in
    *" $name "*) ;;
    *) echo "::error::optional name $name is not in secrets or vars"; exit 1 ;;
  esac
  optional="$optional$name "
done <<<"${INPUT_OPTIONAL:-}"
is_optional() { case "$optional" in *" $1 "*) return 0 ;; esac; return 1; }

if [ -z "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ]; then
  echo "::error::no OIDC token: add 'permissions: id-token: write' to the job"
  exit 1
fi

# Same naming as github-config terraform/ci_roles.tf and secrets/layout.py.
if [ -n "$env_name" ]; then
  role="github-ci/${repo}--$(printf '%s' "$env_name" | sed 's/[^A-Za-z0-9_+=,.@-]/_/g')"
  env_container="/github/${repo}/env/$(printf '%s' "$env_name" | sed 's/[^A-Za-z0-9_+=.@-]/_/g')"
  env_params="/github/${repo}/env/$(printf '%s' "$env_name" | sed 's/[^A-Za-z0-9_.-]/_/g')/"
else
  role="github-ci/${repo}"
  env_container=""
  env_params=""
fi

# Throttling and transient errors are retried by the AWS CLI; a call that
# still fails after the retries is an error.
export AWS_RETRY_MODE=${AWS_RETRY_MODE:-standard}
export AWS_MAX_ATTEMPTS=${AWS_MAX_ATTEMPTS:-5}

# aws_call ARGS...: one AWS call, its answer in $work/out. Sets `rstatus`:
#   ok      the call succeeded
#   absent  the value does not exist (ResourceNotFoundException, ParameterNotFound)
#   denied  AccessDenied
#   error   anything else (throttling after the retries, network, ...)
# and `rcode`, the AWS error code. AWS's message is never printed.
aws_call() {
  rcode=""
  if aws "$@" > "$work/out" 2> "$work/err"; then
    rstatus=ok
    return 0
  fi
  rcode=$(sed -n 's/.*An error occurred (\([A-Za-z0-9]*\)).*/\1/p' "$work/err" | head -n 1)
  : > "$work/out"
  case "$rcode" in
    ResourceNotFoundException|ParameterNotFound) rstatus=absent ;;
    AccessDenied|AccessDeniedException) rstatus=denied ;;
    *) rstatus=error; rcode=${rcode:-no answer from AWS} ;;
  esac
}

# one_doc FILTER FILE: FILE holds exactly one JSON document, and FILTER is
# true for it (no second document, no trailing garbage).
one_doc() {
  jq -es "length == 1 and (.[0] | $1)" "$2" >/dev/null 2>&1
}

# has_nul FILE: the value holds a NUL byte (neither masking nor GITHUB_ENV
# can carry one).
has_nul() {
  ! tr -d '\000' < "$1" | cmp -s - "$1"
}

# finish_value FILE: unless exact-values, drop trailing newlines exactly as
# v1's command substitution did, in one pass. Runs after the NUL check, so
# the shell can hold the value; xtrace is off.
finish_value() {
  local v
  [ "$exact" = yes ] && return 0
  v=$(cat "$1")
  printf '%s' "$v" > "$1"
  v=""
}

token=$(curl -sSf -H "Authorization: bearer $ACTIONS_ID_TOKEN_REQUEST_TOKEN" \
  "${ACTIONS_ID_TOKEN_REQUEST_URL}&audience=sts.amazonaws.com" | jq -r .value)
echo "::add-mask::$token"
aws_call sts assume-role-with-web-identity --region "$AWS_REGION" \
  --role-arn "arn:aws:iam::${ACCOUNT}:role/${role}" \
  --role-session-name "gha-${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT:-1}" \
  --web-identity-token "$token" --duration-seconds 900 --output json
unset token
if [ "$rstatus" != ok ] || ! one_doc '.Credentials | type == "object" and ([.AccessKeyId, .SecretAccessKey, .SessionToken] | all(type == "string"))' "$work/out"; then
  echo "::error::cannot assume ${role}: ${rcode:-unexpected answer}"
  echo "::error::the repo needs a secret or variable in zodl-inc/github-config, and an environment role needs the job to run in that environment"
  exit 1
fi
AWS_ACCESS_KEY_ID=$(jq -r .Credentials.AccessKeyId "$work/out")
AWS_SECRET_ACCESS_KEY=$(jq -r .Credentials.SecretAccessKey "$work/out")
AWS_SESSION_TOKEN=$(jq -r .Credentials.SessionToken "$work/out")
export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
echo "::add-mask::$AWS_SECRET_ACCESS_KEY"
echo "::add-mask::$AWS_SESSION_TOKEN"
: > "$work/out"

# get_secret ID FILE [raw]: the SecretString of ID into FILE (finish_value
# applied unless raw; raw also keeps an empty SecretString as ok).
# Sets `sstatus`: ok, absent (missing, no current version, or empty), denied,
# malformed (no string SecretString, e.g. a binary secret, or not exactly one
# JSON answer), nul (holds a NUL byte) or error; `scode`.
get_secret() {
  aws_call secretsmanager get-secret-value --region "$AWS_REGION" --secret-id "$1" --output json
  sstatus=$rstatus; scode=$rcode
  : > "$2"
  if [ "$rstatus" = ok ]; then
    if ! one_doc 'type == "object" and (.SecretString | type) == "string"' "$work/out"; then
      sstatus=malformed
    else
      jq -j '.SecretString' "$work/out" > "$2"
      if has_nul "$2"; then
        sstatus=nul; : > "$2"
      elif [ "${3:-}" != raw ]; then
        finish_value "$2"
        [ -s "$2" ] || sstatus=absent
      fi
    fi
  fi
  : > "$work/out"
}

# read_container ID FILE: a JSON container, read as is. `cstatus`: absent
# (ResourceNotFound), empty (SecretString exactly "": a container created
# without values), ok (exactly one JSON object), malformed (anything else,
# whitespace or newlines only included), denied or error.
read_container() {
  get_secret "$1" "$2" raw
  cstatus=$sstatus; ccode=$scode
  [ "$cstatus" = nul ] && cstatus=malformed
  if [ "$cstatus" = ok ]; then
    if [ ! -s "$2" ]; then
      cstatus=empty
    elif ! one_doc 'type == "object"' "$2"; then
      cstatus=malformed
    fi
  fi
  [ "$cstatus" = ok ] || printf '{}' > "$2"
}

# container_get FILE NAME OUT: the string value of NAME into OUT
# (finish_value applied). Sets `kstatus`: ok, absent (no key, null or ""),
# malformed (not a string), nul (holds a NUL byte).
container_get() {
  : > "$3"
  case "$(jq -r --arg k "$2" '.[$k] | type' "$1")" in
    null) kstatus=absent ;;
    string)
      jq -j --arg k "$2" '.[$k]' "$1" > "$3"
      if has_nul "$3"; then kstatus=nul; : > "$3"; return; fi
      finish_value "$3"
      if [ -s "$3" ]; then kstatus=ok; else kstatus=absent; fi ;;
    *) kstatus=malformed ;;
  esac
}

# emit_mask FILE: one ::add-mask:: per non-empty line, escaped as workflow
# command data, before the value goes anywhere else.
emit_mask() {
  local line
  while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    line=${line//'%'/%25}
    line=${line//$'\r'/%0D}
    printf '::add-mask::%s\n' "$line"
  done < "$1"
}

# write_env NAME FILE: NAME=<FILE's bytes> into GITHUB_ENV, as a heredoc
# with a random delimiter that does not occur in the value.
write_env() {
  local delim
  while :; do
    delim="EOF_$(openssl rand -hex 16)"
    grep -qxF -- "$delim" "$2" || break
  done
  { printf '%s<<%s\n' "$1" "$delim"; cat "$2"; printf '\n%s\n' "$delim"; } >> "$GITHUB_ENV"
}

write_empty() { printf '%s=\n' "$1" >> "$GITHUB_ENV"; }

missing=()
failed=()
val="$work/value"

# secret_required NAME: environment container, environment per-secret, repo
# container, repo per-secret, org. Sets `found` (value in $val) or fails.
# A location the role is not granted answers AccessDenied and is skipped (the
# roles are granted only the places that exist); every other failure stops
# the lookup, so a lower place never shadows an unreadable higher one.
secret_required() {
  local name=$1
  found=no; reason=""
  if [ -n "$env_container" ]; then
    case "$env_cstatus" in
      ok)
        container_get "$work/env.json" "$name" "$val"
        case "$kstatus" in
          ok) found=yes; return ;;
          malformed) reason="the value in the environment container is not a string"; return ;;
          nul) reason="the value in the environment container holds a NUL byte"; return ;;
        esac ;;
      absent|empty|denied) ;;
      malformed) reason="the environment container is not a JSON object"; return ;;
      *) reason="environment container: $env_ccode"; return ;;
    esac
    get_secret "${env_container}/${name}" "$val"
    case "$sstatus" in
      ok) found=yes; return ;;
      absent|denied) ;;
      malformed) reason="environment secret: not a string secret"; return ;;
      nul) reason="environment secret: holds a NUL byte"; return ;;
      *) reason="environment secret: $scode"; return ;;
    esac
  fi
  case "$repo_cstatus" in
    ok)
      container_get "$work/repo.json" "$name" "$val"
      case "$kstatus" in
        ok) found=yes; return ;;
        malformed) reason="the value in the repo container is not a string"; return ;;
        nul) reason="the value in the repo container holds a NUL byte"; return ;;
      esac ;;
    absent|empty|denied) ;;
    malformed) reason="the repo container is not a JSON object"; return ;;
    *) reason="repo container: $repo_ccode"; return ;;
  esac
  for where in repo org; do
    if [ "$where" = repo ]; then id="/github/${repo}/${name}"; else id="/github/_org/${name}"; fi
    get_secret "$id" "$val"
    case "$sstatus" in
      ok) found=yes; return ;;
      absent|denied) ;;
      malformed) reason="$where secret: not a string secret"; return ;;
      nul) reason="$where secret: holds a NUL byte"; return ;;
      *) reason="$where secret: $scode"; return ;;
    esac
  done
}

# secret_optional NAME: only the job's own container, read as a whole: the
# environment container when `environment` is set, else the repo container.
# Absent only when that container was read (or does not exist) and has no
# value for NAME. AccessDenied, any other error and a malformed container or
# value fail.
secret_optional() {
  local name=$1 label file st code
  found=no; reason=""; notice_why=""
  if [ -n "$env_container" ]; then
    label="environment container"; file="$work/env.json"; st=$env_cstatus; code=$env_ccode
  else
    label="repo container"; file="$work/repo.json"; st=$repo_cstatus; code=$repo_ccode
  fi
  case "$st" in
    ok)
      container_get "$file" "$name" "$val"
      case "$kstatus" in
        ok) found=yes ;;
        absent) found=absent ;;
        nul) reason="the value in the $label holds a NUL byte" ;;
        *) reason="the value in the $label is not a string" ;;
      esac ;;
    absent) found=absent ;;
    empty) found=absent; notice_why="the $label is empty" ;;
    denied) reason="$label: AccessDenied (optional secrets must be in the $label, readable by the role)" ;;
    malformed) reason="the $label is not a JSON object" ;;
    *) reason="$label: $code" ;;
  esac
}

if [ ${#secret_specs[@]} -gt 0 ]; then
  read_container "/github/${repo}/actions" "$work/repo.json"
  repo_cstatus=$cstatus; repo_ccode=$ccode
  env_cstatus=absent; env_ccode=""
  if [ -n "$env_container" ]; then
    read_container "$env_container" "$work/env.json"
    env_cstatus=$cstatus; env_ccode=$ccode
  fi
  for spec in "${secret_specs[@]}"; do
    out=${spec%%=*}; name=${spec#*=}
    if is_optional "$out"; then
      secret_optional "$name"
      case "$found" in
        yes) emit_mask "$val"; write_env "$out" "$val"; echo "secret $out (optional)" ;;
        absent)
          write_empty "$out"
          echo "::notice::optional secret $out is not set${notice_why:+ ($notice_why)}: exported empty" ;;
        *) failed+=("secret $out: $reason") ;;
      esac
    else
      secret_required "$name"
      if [ "$found" = yes ]; then
        emit_mask "$val"; write_env "$out" "$val"; echo "secret $out"
      elif [ -n "$reason" ]; then
        failed+=("secret $out: $reason")
      else
        missing+=("secret $name")
      fi
    fi
    : > "$val"
  done
  rm -f "$work/repo.json" "$work/env.json"
fi

if [ ${#var_specs[@]} -gt 0 ]; then
  # The repo's and the environment's variables, each path read as a whole.
  # Any failure to read one fails every variable: the roles can always read
  # both paths.
  var_problem=""
  i=0
  for path in "/github/${repo}/" ${env_params:+"$env_params"}; do
    i=$((i + 1))
    label="repo variables"; [ "$path" = "$env_params" ] && label="environment variables"
    aws_call ssm get-parameters-by-path --region "$AWS_REGION" --path "$path" --output json
    if [ "$rstatus" = ok ]; then
      if one_doc '(type == "object") and ((.Parameters | type) == "array")
                and all(.Parameters[]; type == "object" and (.Name | type) == "string" and (.Value | type) == "string")' \
           "$work/out"; then
        cp "$work/out" "$work/params$i.json"
      else
        var_problem=${var_problem:-"$label: unexpected answer"}
      fi
    else
      code=$rcode; [ "$rstatus" = denied ] && code=AccessDenied
      var_problem=${var_problem:-"$label: $code"}
    fi
    : > "$work/out"
  done
  for spec in "${var_specs[@]}"; do
    out=${spec%%=*}; name=${spec#*=}
    if [ -n "$var_problem" ]; then
      failed+=("variable $out: $var_problem"); continue
    fi
    : > "$val"; nul=no
    # The environment's value wins over the repo's.
    for f in "$work/params2.json" "$work/params1.json"; do
      [ -f "$f" ] || continue
      if [ "$f" = "$work/params2.json" ]; then p=$env_params; else p="/github/${repo}/"; fi
      jq -j --arg n "$p$name" 'first(.Parameters[] | select(.Name == $n) | .Value) // ""' "$f" > "$val"
      if has_nul "$val"; then nul=yes; break; fi
      finish_value "$val"
      [ -s "$val" ] && break
    done
    if [ "$nul" = yes ]; then
      failed+=("variable $out: holds a NUL byte"); : > "$val"; continue
    fi
    if [ ! -s "$val" ] && ! is_optional "$out"; then
      # Org variables: granted only when visible to the repo.
      aws_call ssm get-parameter --region "$AWS_REGION" --name "/github/_org/${name}" --output json
      case "$rstatus" in
        ok)
          if one_doc '(.Parameter.Value | type) == "string"' "$work/out"; then
            jq -j '.Parameter.Value' "$work/out" > "$val"
            if has_nul "$val"; then
              failed+=("variable $out: org variable: holds a NUL byte"); : > "$val"; : > "$work/out"; continue
            fi
            finish_value "$val"
          else
            failed+=("variable $out: org variable: unexpected answer"); : > "$work/out"; continue
          fi ;;
        absent|denied) ;;
        *) failed+=("variable $out: org variable: $rcode"); : > "$work/out"; continue ;;
      esac
      : > "$work/out"
    fi
    if [ -s "$val" ]; then
      write_env "$out" "$val"
      if is_optional "$out"; then echo "variable $out (optional)"; else echo "variable $out"; fi
    elif is_optional "$out"; then
      write_empty "$out"
      echo "::notice::optional variable $out is not set: exported empty"
    else
      missing+=("variable $name")
    fi
    : > "$val"
  done
fi

rc=0
if [ ${#missing[@]} -gt 0 ]; then
  printf '::error::not found or not readable: %s\n' "${missing[@]}"
  rc=1
fi
if [ ${#failed[@]} -gt 0 ]; then
  printf '::error::read failed: %s\n' "${failed[@]}"
  rc=1
fi
exit "$rc"
