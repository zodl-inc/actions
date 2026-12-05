#!/usr/bin/env bash
# Tests of aws-secrets.sh against a fake AWS CLI (bin/aws), no credentials.
# Run: aws-secrets/test/run.sh   (BASH=/path/to/bash to pick the shell under test)
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
script="$here/../aws-secrets.sh"
shell=${TEST_BASH:-bash}
fails=0 passes=0
envc=/github/demo/env/release
repoc=/github/demo/actions

esc() { printf '%s' "$1" | tr / %; }
setup() {
  FAKE_DIR=$(mktemp -d)
  mkdir -p "$FAKE_DIR/sm" "$FAKE_DIR/ssm" "$FAKE_DIR/ssmpath" "$FAKE_DIR/tmp"
  : > "$FAKE_DIR/env"; : > "$FAKE_DIR/calls"
  INPUT_SECRETS="" INPUT_VARS="" INPUT_OPTIONAL="" INPUT_ENVIRONMENT="" INPUT_EXACT_VALUES="" FAKE_ERR_TEXT="" XTRACE=""
}
sm() { printf '%s' "$2" > "$FAKE_DIR/sm/$(esc "$1")"; }
smbin() { : > "$FAKE_DIR/sm/$(esc "$1").bin"; }
smraw() { printf '%s' "$2" > "$FAKE_DIR/sm/$(esc "$1").raw"; }
smerr() { printf '%s' "$2" > "$FAKE_DIR/sm/$(esc "$1").err"; }
param() { printf '%s' "$2" > "$FAKE_DIR/ssm/$(esc "$1")"; }
paramerr() { printf '%s' "$2" > "$FAKE_DIR/ssm/$(esc "$1").err"; }
paramraw() { printf '%s' "$2" > "$FAKE_DIR/ssm/$(esc "$1").raw"; }
patherr() { printf '%s' "$2" > "$FAKE_DIR/ssmpath/$(esc "$1").err"; }
pathraw() { printf '%s' "$2" > "$FAKE_DIR/ssmpath/$(esc "$1").raw"; }
run() {
  env -i PATH="$here/bin:$PATH" HOME="$FAKE_DIR" \
    GITHUB_REPOSITORY="zodl-inc/demo" GITHUB_RUN_ID=1 GITHUB_ENV="$FAKE_DIR/env" RUNNER_TEMP="$FAKE_DIR/tmp" \
    ACTIONS_ID_TOKEN_REQUEST_URL="https://token.invalid/?x=1" ACTIONS_ID_TOKEN_REQUEST_TOKEN=t \
    FAKE_DIR="$FAKE_DIR" FAKE_ERR_TEXT="$FAKE_ERR_TEXT" AWS_REGION=us-east-1 \
    INPUT_SECRETS="$INPUT_SECRETS" INPUT_VARS="$INPUT_VARS" INPUT_OPTIONAL="$INPUT_OPTIONAL" \
    INPUT_ENVIRONMENT="$INPUT_ENVIRONMENT" INPUT_EXACT_VALUES="$INPUT_EXACT_VALUES" LC_ALL=C.UTF-8 \
    "$shell" $XTRACE "$script" > "$FAKE_DIR/out" 2>&1
  rc=$?
  parse_env
}
# The runner's reading of GITHUB_ENV: NAME=value lines and NAME<<DELIM
# heredocs (lines joined with \n). One file per key under parsed/.
parse_env() {
  rm -rf "$FAKE_DIR/parsed"; mkdir -p "$FAKE_DIR/parsed"; : > "$FAKE_DIR/parsed/.keys"; : > "$FAKE_DIR/parsed/.bad"
  awk -v dir="$FAKE_DIR/parsed" '
    function put(k, v) { printf "%s", v > (dir "/" k); close(dir "/" k); print k >> (dir "/.keys") }
    inh { if ($0 == d) { inh = 0; put(k, v); next } v = first ? $0 : v "\n" $0; first = 0; next }
    { eq = index($0, "="); hd = index($0, "<<")
      if (eq > 0 && (hd == 0 || eq < hd)) put(substr($0, 1, eq - 1), substr($0, eq + 1))
      else if (hd > 0) { k = substr($0, 1, hd - 1); d = substr($0, hd + 2); inh = 1; first = 1; v = "" }
      else print $0 >> (dir "/.bad") }
    END { if (inh) print "unterminated" >> (dir "/.bad") }' "$FAKE_DIR/env"
}
check() {  # description command...
  local d=$1; shift
  if "$@"; then passes=$((passes + 1)); else fails=$((fails + 1)); echo "FAIL: $d"; sed 's/^/    /' "$FAKE_DIR/out"; fi
}
rc_is() { [ "$rc" = "$1" ]; }
# val_is NAME VALUE: the exported value, byte for byte.
val_is() { [ -f "$FAKE_DIR/parsed/$1" ] && printf '%s' "$2" | cmp -s - "$FAKE_DIR/parsed/$1"; }
unset_() { ! grep -qx -- "$1" "$FAKE_DIR/parsed/.keys"; }
keys_are() { [ "$(sort "$FAKE_DIR/parsed/.keys" | tr '\n' ' ')" = "$1" ] && [ ! -s "$FAKE_DIR/parsed/.bad" ]; }
env_empty() { [ ! -s "$FAKE_DIR/env" ]; }
out_has() { grep -qF -- "$1" "$FAKE_DIR/out"; }
# No value outside the ::add-mask:: lines of the runner protocol.
no_leak() { ! grep -v '^::add-mask::' "$FAKE_DIR/out" | grep -qF -- "$1"; }
# The mask line comes before every other mention of the export.
masked_first() {  # mask-data export-name
  local m s
  m=$(grep -nxF -- "::add-mask::$1" "$FAKE_DIR/out" | head -n 1 | cut -d: -f1)
  s=$(grep -n -- "$2" "$FAKE_DIR/out" | grep -v add-mask | head -n 1 | cut -d: -f1)
  [ -n "$m" ] && [ -n "$s" ] && [ "$m" -lt "$s" ]
}
no_aws_calls() { [ ! -s "$FAKE_DIR/calls" ]; }
no_tmp_left() { [ -z "$(ls -A "$FAKE_DIR/tmp")" ]; }

echo "shell under test: $("$shell" -c 'echo $BASH_VERSION')"

# ---------------------------------------------------------------- required
setup; INPUT_ENVIRONMENT=release; INPUT_SECRETS=$'REQ_A\nOUT=REQ_B'
sm "$envc" '{"REQ_A":"value-a","REQ_B":"value-b"}'
run
check "required: found in the environment container" rc_is 0
check "required: value exported" val_is REQ_A value-a
check "required: ENV=NAME exported under ENV" val_is OUT value-b
check "required: masked before anything else" masked_first value-a REQ_A
check "required: not printed" no_leak value-a
check "required: temporary files removed" no_tmp_left

setup; INPUT_ENVIRONMENT=release; INPUT_SECRETS=$'REQ_A\nREQ_MISSING'
sm "$envc" '{"REQ_A":"value-a"}'
run
check "required: a missing name fails" rc_is 1
check "required: the error names it" out_has "::error::not found or not readable: secret REQ_MISSING"

setup; INPUT_SECRETS=REQ_ORG
sm /github/_org/REQ_ORG org-value
run
check "required: org fallback past places the role is not granted" rc_is 0
check "required: org value exported" val_is REQ_ORG org-value

setup; INPUT_SECRETS=REQ_A
sm /github/demo/REQ_A per-secret
run
check "required: per-secret repo value" val_is REQ_A per-secret

setup; INPUT_ENVIRONMENT=release; INPUT_SECRETS=REQ_A
smerr "$envc" ThrottlingException
sm /github/_org/REQ_A org-value
run
check "required: an unreadable environment container is not skipped for a lower value" rc_is 1
check "required: the error names the place and code" out_has "::error::read failed: secret REQ_A: environment container: ThrottlingException"
check "required: nothing exported" unset_ REQ_A

setup; INPUT_SECRETS=REQ_A
smerr /github/demo/REQ_A InternalServiceError
sm /github/_org/REQ_A org-value
run
check "required: a failing repo per-secret read is not skipped" rc_is 1
check "required: the error names it" out_has "secret REQ_A: repo secret: InternalServiceError"

setup; INPUT_SECRETS=REQ_A
smerr /github/_org/REQ_A NETWORK
run
check "required: org read without an answer fails" rc_is 1
check "required: the error says so" out_has "secret REQ_A: org secret: no answer from AWS"

setup; INPUT_ENVIRONMENT=release; INPUT_SECRETS=REQ_A
sm "$envc" '{"REQ_A":7}'
run
check "required: a non-string value fails" rc_is 1
check "required: the error says not a string" out_has "the value in the environment container is not a string"

setup; INPUT_SECRETS=REQ_A
smbin /github/demo/REQ_A
run
check "required: a binary secret fails (never the text None)" rc_is 1
check "required: the error says not a string secret" out_has "secret REQ_A: repo secret: not a string secret"

setup; INPUT_SECRETS=REQ_A
smraw "$repoc" '{"Name":"x"}'
run
check "required: an answer without SecretString is malformed" rc_is 1
check "required: the error says the container is malformed" out_has "the repo container is not a JSON object"

# ---------------------------------------------------------------- values, default (as v1: trailing newlines removed)
setup; INPUT_ENVIRONMENT=release; INPUT_SECRETS=$'TRAIL\nMULTI\nINNER\nUTF'; INPUT_VARS=$'VTRAIL'
sm "$envc" "$(jq -n '{TRAIL: "trail-value\n\n\n", MULTI: "line-one\nline-two\n", INNER: "a\n\nb", UTF: "caf\u00e9-\u00fc-\u5024\n"}')"
param /github/demo/VTRAIL $'var-value\n\n'
run
check "default: all exported" rc_is 0
check "default: trailing newlines removed" val_is TRAIL trail-value
check "default: multi-line, trailing newline removed" val_is MULTI $'line-one\nline-two'
check "default: inner newlines kept" val_is INNER $'a\n\nb'
check "default: non-ASCII value kept" val_is UTF $'caf\xc3\xa9-\xc3\xbc-\xe5\x80\xa4'
check "default: variable trailing newlines removed" val_is VTRAIL var-value
check "locale: the AWS CLI gets the caller's locale, not C" bash -c "[ \"\$(cat '$FAKE_DIR/aws-locale')\" = C.UTF-8 ]"

setup; INPUT_SECRETS=$'REQ_NL'
sm /github/demo/REQ_NL $'\n\n'
run
check "default: a value of newlines only is missing, as in v1" rc_is 1
check "default: named missing" out_has "::error::not found or not readable: secret REQ_NL"

setup; INPUT_ENVIRONMENT=release; INPUT_SECRETS=OPT_NL; INPUT_OPTIONAL=OPT_NL
sm "$envc" '{"OPT_NL":"\n"}'
run
check "default: optional of newlines only = absent" rc_is 0
check "default: exported empty" val_is OPT_NL ""

setup; INPUT_SECRETS=REQ_A; INPUT_EXACT_VALUES=yes
run
check "exact-values: anything but true/false refused" rc_is 1
check "exact-values: before any AWS call" no_aws_calls

# ---------------------------------------------------------------- values, exact-values: true (byte for byte)
setup; INPUT_ENVIRONMENT=release; INPUT_EXACT_VALUES=true; INPUT_SECRETS=$'TRAIL\nONLYNL\nMULTI\nPCT\nINJ\nCR'
sm "$envc" "$(jq -n '{TRAIL: "trail-value\n", ONLYNL: "\n", MULTI: "line-one\nline-two\n\nline-four", PCT: "pc%25t-value", INJ: "first\nINJECTED=1\nEOF\nOTHER<<X\nmore", CR: "cr-value\r"}')"
run
check "values: all exported" rc_is 0
check "values: trailing newline kept" val_is TRAIL $'trail-value\n'
check "values: newline only is a value, kept" val_is ONLYNL $'\n'
check "values: multi-line kept" val_is MULTI $'line-one\nline-two\n\nline-four'
check "values: injection attempt stays one value" val_is INJ $'first\nINJECTED=1\nEOF\nOTHER<<X\nmore'
check "values: no extra variable created" keys_are "CR INJ MULTI ONLYNL PCT TRAIL "
check "values: every line of a multi-line value masked" bash -c "grep -qx '::add-mask::line-one' '$FAKE_DIR/out' && grep -qx '::add-mask::line-four' '$FAKE_DIR/out'"
check "values: % escaped in the mask command" out_has "::add-mask::pc%2525t-value"
check "values: CR escaped in the mask command" out_has "::add-mask::cr-value%0D"
check "values: none printed" no_leak line-two

setup; INPUT_EXACT_VALUES=true; INPUT_VARS=VTRAIL
param /github/demo/VTRAIL $'var-value\n'
run
check "exact-values: variable trailing newline kept" val_is VTRAIL $'var-value\n'

# ---------------------------------------------------------------- NUL bytes
for who in required optional; do
  setup; INPUT_ENVIRONMENT=release; INPUT_SECRETS=NUL_A; [ "$who" = optional ] && INPUT_OPTIONAL=NUL_A
  sm "$envc" '{"NUL_A":"nul-prefix\u0000nul-suffix"}'
  run
  check "nul: $who container value refused" rc_is 1
  check "nul: $who named" out_has "secret NUL_A: the value in the environment container holds a NUL byte"
  check "nul: $who nothing exported" unset_ NUL_A
  check "nul: $who not printed" no_leak nul-prefix
done
setup; INPUT_SECRETS=NUL_P
printf 'plain-a\000plain-b' > "$FAKE_DIR/sm/$(esc /github/demo/NUL_P)"
run
check "nul: plain secret refused" rc_is 1
check "nul: plain secret named" out_has "secret NUL_P: repo secret: holds a NUL byte"
check "nul: plain secret not printed" no_leak plain-a
setup; INPUT_VARS=NUL_V
printf 'var-a\000var-b' > "$FAKE_DIR/ssm/$(esc /github/demo/NUL_V)"
run
check "nul: variable refused" rc_is 1
check "nul: variable named" out_has "variable NUL_V: holds a NUL byte"
setup; INPUT_VARS=NUL_O
printf 'org-a\000org-b' > "$FAKE_DIR/ssm/$(esc /github/_org/NUL_O)"
run
check "nul: org variable refused" rc_is 1

# ---------------------------------------------------------------- answers with more than one JSON document
setup; INPUT_SECRETS=MD_A
smraw /github/demo/MD_A '{} {"SecretString":"md-value"}'
run
check "multi-doc: secret answer refused" rc_is 1
check "multi-doc: named not a string secret" out_has "secret MD_A: repo secret: not a string secret"
check "multi-doc: nothing exported" unset_ MD_A
setup; INPUT_SECRETS=MD_A
smraw /github/demo/MD_A '{"SecretString":"md-value"} garbage'
run
check "multi-doc: trailing garbage refused" rc_is 1
setup; INPUT_ENVIRONMENT=release; INPUT_SECRETS=MD_A; INPUT_OPTIONAL=MD_A
smraw "$envc" '{"SecretString":"{}"} {"SecretString":"{\"MD_A\":\"x\"}"}'
run
check "multi-doc: container answer refused" rc_is 1
check "multi-doc: container named malformed" out_has "the environment container is not a JSON object"
for who in required optional; do
  setup; INPUT_VARS=MD_V; [ "$who" = optional ] && INPUT_OPTIONAL=MD_V
  pathraw /github/demo/ '{"Parameters":[{"Name":"/github/demo/MD_V","Value":1}]} {"Parameters":[]}'
  run
  check "multi-doc: $who variables answer refused" rc_is 1
  check "multi-doc: $who named unexpected answer" out_has "variable MD_V: repo variables: unexpected answer"
done
setup; INPUT_VARS=MD_O
paramraw /github/_org/MD_O '{} {"Parameter":{"Value":"x"}}'
run
check "multi-doc: org variable answer refused" rc_is 1
check "multi-doc: org variable named" out_has "variable MD_O: org variable: unexpected answer"
setup; INPUT_SECRETS=REQ_A
printf '%s' '{} {"Credentials":{"AccessKeyId":"a","SecretAccessKey":"b","SessionToken":"c"}}' > "$FAKE_DIR/sts.raw"
run
check "multi-doc: STS answer refused" rc_is 1
check "multi-doc: STS named" out_has "::error::cannot assume github-ci/demo: unexpected answer"

setup; INPUT_ENVIRONMENT=release; INPUT_SECRETS=REQ_A; XTRACE=-x
sm "$envc" '{"REQ_A":"xtrace-canary"}'
run
check "xtrace: inherited -x is switched off" rc_is 0
check "xtrace: value not traced" no_leak xtrace-canary

setup; INPUT_SECRETS=REQ_A; FAKE_ERR_TEXT="secret-in-error-canary"
smerr /github/_org/REQ_A ThrottlingException
run
check "errors: AWS's message is never printed" no_leak secret-in-error-canary

# ---------------------------------------------------------------- names
for bad in 'FOO<<X' 'A=B=C' '=NAME' 'NAME=' '1ABC' 'A B' 'A%0AB' $'A\rB' 'A-B' 'A::B' 'É'; do
  setup; INPUT_SECRETS=$bad
  run
  check "names: '$bad' refused in secrets" rc_is 1
  check "names: '$bad' refused before any AWS call" no_aws_calls
  check "names: '$bad' writes nothing" env_empty
done
setup; INPUT_VARS='X<<Y'
run
check "names: refused in vars" rc_is 1
check "names: vars error names the line" out_has "::error::vars, line 1: expected NAME or ENV_NAME=NAME"
setup; INPUT_SECRETS=A; INPUT_OPTIONAL='A<<B'
run
check "names: refused in optional" rc_is 1
check "names: before any AWS call" no_aws_calls
setup; INPUT_SECRETS=REQ_A; INPUT_OPTIONAL=TYPO
run
check "names: optional name not in secrets or vars fails" rc_is 1
check "names: the error names it" out_has "::error::optional name TYPO is not in secrets or vars"
check "names: before any AWS call" no_aws_calls

# ---------------------------------------------------------------- optional secrets
setup; INPUT_ENVIRONMENT=release; INPUT_SECRETS=$'REQ_A\nOPT_A\nOPT_B'; INPUT_OPTIONAL=$'OPT_A\nOPT_B'
sm "$envc" '{"REQ_A":"value-a","OPT_A":"opt-value"}'
run
check "optional: absent key does not fail" rc_is 0
check "optional: present value exported" val_is OPT_A opt-value
check "optional: absent exported empty" val_is OPT_B ""
check "optional: notice names the absent one" out_has "::notice::optional secret OPT_B is not set: exported empty"
check "optional: present value masked first" masked_first opt-value OPT_A
check "optional: value not printed" no_leak opt-value

for case in 'ResourceNotFoundException:never set' 'EMPTY:empty container' 'KEYEMPTY:empty string' 'KEYNULL:null'; do
  kind=${case%%:*}
  setup; INPUT_ENVIRONMENT=release; INPUT_SECRETS=OPT_A; INPUT_OPTIONAL=OPT_A
  case "$kind" in
    EMPTY) sm "$envc" '' ;;
    KEYEMPTY) sm "$envc" '{"OPT_A":""}' ;;
    KEYNULL) sm "$envc" '{"OPT_A":null}' ;;
    *) smerr "$envc" "$kind" ;;
  esac
  run
  check "optional: ${case#*:} = absent" rc_is 0
  check "optional: ${case#*:} exported empty" val_is OPT_A ""
done

# ---------------------------------------------------------------- empty and whitespace containers
setup; INPUT_ENVIRONMENT=release; INPUT_SECRETS=OPT_A; INPUT_OPTIONAL=OPT_A
sm "$envc" ''
run
check "container: empty, optional = absent" rc_is 0
check "container: empty, the notice says so" out_has "::notice::optional secret OPT_A is not set (the environment container is empty): exported empty"
for body in $'\n' $'\n\n\n' '   ' $'\t'; do
  for who in optional required; do
    setup; INPUT_ENVIRONMENT=release; INPUT_SECRETS=C_A; [ "$who" = optional ] && INPUT_OPTIONAL=C_A
    sm "$envc" "$body"
    sm /github/_org/C_A org-value
    run
    check "container: whitespace-only, $who fails (validated, not empty)" rc_is 1
    check "container: whitespace-only, $who named malformed" out_has "secret C_A: the environment container is not a JSON object"
    check "container: whitespace-only, $who no fallback export" unset_ C_A
  done
done
setup; INPUT_ENVIRONMENT=release; INPUT_SECRETS=C_A
sm "$envc" ''
sm /github/_org/C_A org-value
run
check "container: empty, required continues to lower places" val_is C_A org-value

# ---------------------------------------------------------------- long newline suffix
nl10k=$(head -c 10000 /dev/zero | tr '\000' '\n'; printf x); nl10k=${nl10k%x}
setup; INPUT_SECRETS=$'BIG\nBIGC'; INPUT_ENVIRONMENT=release
printf 'big-value%s' "$nl10k" > "$FAKE_DIR/sm/$(esc /github/demo/env/release/BIG)"
jq -n --arg v "bigc-value$nl10k" '{BIGC: $v}' > "$FAKE_DIR/sm/$(esc "$envc")"
start=$(date +%s); run; took=$(( $(date +%s) - start ))
check "newlines: 10k trailing newlines stripped (plain)" val_is BIG big-value
check "newlines: 10k trailing newlines stripped (container)" val_is BIGC bigc-value
check "newlines: 10k trailing newlines in under 20 s (took ${took}s)" [ "$took" -lt 20 ]
setup; INPUT_SECRETS=BIG; INPUT_ENVIRONMENT=release; INPUT_EXACT_VALUES=true
printf 'big-value%s' "$nl10k" > "$FAKE_DIR/sm/$(esc /github/demo/env/release/BIG)"
run
check "newlines: exact-values keeps 10k trailing newlines" val_is BIG "big-value$nl10k"

setup; INPUT_SECRETS=OPT_A; INPUT_OPTIONAL=OPT_A
sm "$repoc" '{"OPT_A":"repo-opt"}'
run
check "optional: without an environment, the repo container" val_is OPT_A repo-opt

for loc in env repo; do
  for code in AccessDeniedException ThrottlingException InternalServiceError NETWORK; do
    setup; INPUT_SECRETS=OPT_A; INPUT_OPTIONAL=OPT_A
    if [ "$loc" = env ]; then INPUT_ENVIRONMENT=release; smerr "$envc" "$code"; label="environment container"
    else smerr "$repoc" "$code"; label="repo container"; fi
    run
    check "optional: $code on the $label fails" rc_is 1
    check "optional: $code on the $label exports nothing" unset_ OPT_A
    want=$code; [ "$code" = AccessDeniedException ] && want=AccessDenied; [ "$code" = NETWORK ] && want="no answer from AWS"
    check "optional: $code on the $label named" out_has "::error::read failed: secret OPT_A: $label: $want"
  done
done

setup; INPUT_SECRETS=OPT_A; INPUT_OPTIONAL=OPT_A
sm /github/demo/OPT_A per-secret
sm /github/_org/OPT_A org
run
check "optional: per-secret and org places are not read for optional names" rc_is 1
check "optional: the denied repo container fails, with the rule" out_has "optional secrets must be in the repo container"
check "optional: no per-secret or org call" bash -c "! grep -q 'secret-id /github/demo/OPT_A\|secret-id /github/_org/OPT_A' '$FAKE_DIR/calls'"

for body in 'not json' '["OPT_A"]' '[] {}' '{"a":1} {"b":2}'; do
  setup; INPUT_ENVIRONMENT=release; INPUT_SECRETS=OPT_A; INPUT_OPTIONAL=OPT_A
  sm "$envc" "$body"
  run
  check "optional: container '$body' is malformed" rc_is 1
  check "optional: '$body' named as not a JSON object" out_has "the environment container is not a JSON object"
done

setup; INPUT_ENVIRONMENT=release; INPUT_SECRETS=OPT_A; INPUT_OPTIONAL=OPT_A
smbin "$envc"
run
check "optional: binary container fails" rc_is 1

for v in 12345 true false '{"x":1}' '["x"]'; do
  setup; INPUT_ENVIRONMENT=release; INPUT_SECRETS=OPT_A; INPUT_OPTIONAL=OPT_A
  sm "$envc" "{\"OPT_A\":$v}"
  run
  check "optional: value $v fails" rc_is 1
  check "optional: value $v named as not a string" out_has "secret OPT_A: the value in the environment container is not a string"
done

setup; INPUT_ENVIRONMENT=release; INPUT_SECRETS=$'OUT=OPT_A'; INPUT_OPTIONAL=OUT
sm "$envc" '{"OPT_A":"mapped"}'
run
check "optional: matched on the exported name" val_is OUT mapped

setup; INPUT_ENVIRONMENT=release; INPUT_SECRETS=$'REQ_A\nOPT_A\nOPT_B'; INPUT_OPTIONAL=$'OPT_A\nOPT_B'
sm "$envc" '{"OPT_A":5}'
run
check "report: missing and failed both reported" rc_is 1
check "report: missing one" out_has "::error::not found or not readable: secret REQ_A"
check "report: failed one" out_has "::error::read failed: secret OPT_A: the value in the environment container is not a string"
check "report: the absent optional one still exported empty" val_is OPT_B ""

# ---------------------------------------------------------------- variables
setup; INPUT_ENVIRONMENT=release; INPUT_VARS=$'VAR_A\nVAR_B\nVAR_ENV\nVOUT=VAR_M\nREQ_V'; INPUT_OPTIONAL=$'VAR_A\nVAR_B\nVAR_ENV\nVOUT'
param /github/demo/VAR_A var-a
param /github/demo/VAR_ENV repo-loses
param /github/demo/env/release/VAR_ENV env-wins
param /github/demo/VAR_M mapped-var
param /github/demo/REQ_V $'req-v\n'
run
check "vars: absent optional does not fail" rc_is 0
check "vars: repo value" val_is VAR_A var-a
check "vars: environment value wins" val_is VAR_ENV env-wins
check "vars: optional ENV=NAME" val_is VOUT mapped-var
check "vars: trailing newline removed by default" val_is REQ_V req-v
check "vars: absent optional exported empty" val_is VAR_B ""
check "vars: notice" out_has "::notice::optional variable VAR_B is not set: exported empty"

setup; INPUT_VARS=VAR_A
param /github/_org/VAR_A org-var
run
check "vars: required org value" val_is VAR_A org-var

setup; INPUT_VARS=VAR_A; INPUT_OPTIONAL=VAR_A
param /github/_org/VAR_A org-var
run
check "vars: org is not read for optional names" val_is VAR_A ""
check "vars: no org call for optional names" bash -c "! grep -q 'name /github/_org/VAR_A' '$FAKE_DIR/calls'"

setup; INPUT_VARS=VAR_A
paramerr /github/_org/VAR_A AccessDeniedException
run
check "vars: required org variable not visible = missing (fails)" rc_is 1
check "vars: named missing" out_has "::error::not found or not readable: variable VAR_A"

setup; INPUT_VARS=VAR_A
paramerr /github/_org/VAR_A ThrottlingException
run
check "vars: required org read throttled fails" rc_is 1
check "vars: named with the code" out_has "variable VAR_A: org variable: ThrottlingException"

setup; INPUT_VARS=VAR_A
paramraw /github/_org/VAR_A '{"Parameter":{"Value":3}}'
run
check "vars: org answer with a non-string value fails" rc_is 1

for who in optional required; do
  for code in AccessDeniedException ThrottlingException NETWORK; do
    setup; INPUT_VARS=VAR_A; [ "$who" = optional ] && INPUT_OPTIONAL=VAR_A
    param /github/demo/VAR_A var-a
    patherr /github/demo/ "$code"
    run
    want=$code; [ "$code" = AccessDeniedException ] && want=AccessDenied; [ "$code" = NETWORK ] && want="no answer from AWS"
    check "vars: $who, repo variables $code fails" rc_is 1
    check "vars: $who, repo variables $code named" out_has "variable VAR_A: repo variables: $want"
  done
  setup; INPUT_ENVIRONMENT=release; INPUT_VARS=VAR_A; [ "$who" = optional ] && INPUT_OPTIONAL=VAR_A
  param /github/demo/VAR_A var-a
  patherr /github/demo/env/release/ AccessDeniedException
  run
  check "vars: $who, environment variables denied fails even with a repo value" rc_is 1
  check "vars: $who, named as environment variables" out_has "variable VAR_A: environment variables: AccessDenied"
  for body in 'garbage' '{"Parameters":{}}' '{"Parameters":[{"Name":"/github/demo/VAR_A","Value":5}]}' '{"Parameters":[1]}'; do
    setup; INPUT_VARS=VAR_A; [ "$who" = optional ] && INPUT_OPTIONAL=VAR_A
    pathraw /github/demo/ "$body"
    run
    check "vars: $who, malformed answer '$body' fails" rc_is 1
    check "vars: $who, named unexpected answer" out_has "variable VAR_A: repo variables: unexpected answer"
  done
done

echo "$passes passed, $fails failed"
[ "$fails" -eq 0 ]
