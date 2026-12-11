#!/usr/bin/env bash
set -euo pipefail

detector="$(cd "$(dirname "$0")/.." && pwd)/detect-merge-envs.sh"
summarizer="$(cd "$(dirname "$0")/.." && pwd)/summarize-merge-envs.sh"
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
mkdir -p "$fixture/bin" "$fixture/repo"
cat > "$fixture/bin/curl" <<'CURL'
#!/usr/bin/env bash
if [[ "${CURL_FAIL:-}" == true ]]; then exit 22; fi
printf '%s' "$RESPONSE"
CURL
export REAL_GIT
REAL_GIT=$(command -v git)
cat > "$fixture/bin/git" <<'GIT'
#!/usr/bin/env bash
if [[ "${DIFF_FAIL:-}" == true && "${1:-}" == diff ]]; then exit 1; fi
exec "$REAL_GIT" "$@"
GIT
chmod +x "$fixture/bin/curl" "$fixture/bin/git"
cd "$fixture/repo"
git init -q
git config user.name "Pipeline test"
git config user.email "pipeline-test@example.invalid"
mkdir -p environments/aks environments/network components
printf 'initial\n' > environments/aks/aat.tfvars
printf 'initial\n' > environments/network/prod.tfvars
printf 'initial\n' > components/main.tf
git add .
git commit -qm initial

export PATH="$fixture/bin:$PATH" BUILD_REPOSITORY_NAME=hmcts/aks-cft-deploy
export BUILD_SOURCEBRANCH=refs/heads/main BUILD_REASON=IndividualCI GITHUB_TOKEN=test-token
export SELECTABLE_sbox=true SELECTABLE_preview=true SELECTABLE_demo=true SELECTABLE_ithc=true
export SELECTABLE_ptlsbox=true SELECTABLE_perftest=true SELECTABLE_aat=true SELECTABLE_ptl=true SELECTABLE_prod=true
export PARENT_preview=sbox PARENT_demo=sbox PARENT_ithc=sbox PARENT_ptlsbox=sbox
export PARENT_perftest=sbox PARENT_aat=sbox PARENT_ptl=ptlsbox PARENT_prod=aat

response() {
  RESPONSE=$(jq -cn --arg sha "$BUILD_SOURCEVERSION" --arg label "$1" \
    '[{state:"closed", merged_at:"2026-01-01", base:{ref:"main"}, merge_commit_sha:$sha, labels:[{name:$label}]}]')
  export RESPONSE
}

check() {
  local name="$1" expected_all="$2" expected_targets="$3" expected_reason="${4:-}" output
  output=$(bash "$detector")
  if [[ "$output" != *"variable=mergeRunAllEnvs;isOutput=true]${expected_all}"* ]] ||
     [[ "$output" != *"variable=mergeTargetEnvs;isOutput=true]${expected_targets}"* ]]; then
    printf 'Unexpected result for %s:\n%s\n' "$name" "$output" >&2
    exit 1
  fi
  if [[ -n "$expected_reason" && "$output" != *"variable=mergeScopeReason;isOutput=true]${expected_reason}"* ]]; then
    printf 'Unexpected reason for %s:\n%s\n' "$name" "$output" >&2
    exit 1
  fi
}

printf 'changed\n' >> environments/aks/aat.tfvars
git add . && git commit -qm aat
export BUILD_SOURCEVERSION
BUILD_SOURCEVERSION=$(git rev-parse HEAD)
response aks-upgrade
check single false ',aat,' 'A labelled AKS upgrade changed only recognised environment var-files.'
response other
check unlabelled true ',' 'Merged PR has no aks-upgrade label; retaining all environments.'
response aks-upgrade
CURL_FAIL=true check api-failure true ',' 'GitHub PR lookup failed; retaining all environments.'
DIFF_FAIL=true check diff-failure true ','
RESPONSE='[]' check missing-pr true ','
RESPONSE='[{},{}]' check ambiguous-pr true ','
RESPONSE='invalid' check invalid-response true ','
BUILD_REASON=BatchedCI check batched true ',' 'Batched CI can contain multiple changes; retaining all environments.'
BUILD_REASON=Schedule check scheduled true ',' 'Scheduled builds do not use merge selection; retaining all environments.'
GITHUB_TOKEN='' check missing-token true ','
SELECTABLE_aat='' check unknown-environment true ','
PARENT_prod=sbox check changed-dependencies true ','
BUILD_SOURCEVERSION=0000000000000000000000000000000000000000 check unmatched-commit true ','
RESPONSE=$(jq -c '.[0].merge_commit_sha = "wrong"' <<< "$RESPONSE") check wrong-merge true ','

printf 'changed\n' >> environments/network/prod.tfvars
printf 'changed again\n' >> environments/aks/aat.tfvars
git add . && git commit -qm multiple
BUILD_SOURCEVERSION=$(git rev-parse HEAD)
response aks-upgrade
check multiple false ',aat,prod,'

printf 'changed\n' >> components/main.tf
printf 'changed again\n' >> environments/aks/aat.tfvars
git add . && git commit -qm mixed
BUILD_SOURCEVERSION=$(git rev-parse HEAD)
response aks-upgrade
check mixed true ','

mkdir -p environments/unknown
printf 'new\n' > environments/unknown/prod.tfvars
git add . && git commit -qm unknown-component
BUILD_SOURCEVERSION=$(git rev-parse HEAD)
response aks-upgrade
check unknown-component true ','

git rm -q environments/aks/aat.tfvars
git commit -qm delete
BUILD_SOURCEVERSION=$(git rev-parse HEAD)
response aks-upgrade
check removed true ','

git commit -qm empty --allow-empty
BUILD_SOURCEVERSION=$(git rev-parse HEAD)
response aks-upgrade
check empty true ','

base_branch=$(git branch --show-current)
git checkout -qb feature
printf 'changed\n' >> environments/network/prod.tfvars
git add . && git commit -qm feature
git checkout -q "$base_branch"
git commit -qm unrelated --allow-empty
git merge -q --no-ff feature -m merge
BUILD_SOURCEVERSION=$(git rev-parse HEAD)
response aks-upgrade
check merge-commit false ',prod,'

preview_response=$(jq -cn --arg base "$(git rev-parse HEAD^1)" --arg head "$(git rev-parse HEAD^2)" \
  '{number:928,state:"open",merged_at:null,base:{ref:"main",sha:$base},head:{sha:$head},labels:[{name:"aks-upgrade"}]}')
DETECTION_MODE=pr-preview BUILD_REASON=PullRequest SYSTEM_PULLREQUEST_PULLREQUESTNUMBER=928 \
  RESPONSE="$preview_response" check preview-selected false ',prod,'
preview_unlabelled=$(jq -c '.labels = []' <<< "$preview_response")
DETECTION_MODE=pr-preview BUILD_REASON=PullRequest SYSTEM_PULLREQUEST_PULLREQUESTNUMBER=928 \
  RESPONSE="$preview_unlabelled" check preview-unlabelled true ','
preview_stale=$(jq -c '.head.sha = "0000000000000000000000000000000000000000"' <<< "$preview_response")
DETECTION_MODE=pr-preview BUILD_REASON=PullRequest SYSTEM_PULLREQUEST_PULLREQUESTNUMBER=928 \
  RESPONSE="$preview_stale" check preview-stale true ','
preview_wrong_base=$(jq -c '.base.ref = "other"' <<< "$preview_response")
DETECTION_MODE=pr-preview BUILD_REASON=PullRequest SYSTEM_PULLREQUEST_PULLREQUESTNUMBER=928 \
  RESPONSE="$preview_wrong_base" check preview-other-branch true ','
DETECTION_MODE=pr-preview BUILD_REASON=PullRequest SYSTEM_PULLREQUEST_PULLREQUESTNUMBER=928 \
  CURL_FAIL=true check preview-api-failure true ','

git checkout -qb feature-mixed
printf 'changed\n' >> components/main.tf
git add . && git commit -qm mixed-preview
git checkout -q "$base_branch"
git merge -q --no-ff feature-mixed -m mixed-preview
BUILD_SOURCEVERSION=$(git rev-parse HEAD)
preview_mixed=$(jq -cn --arg base "$(git rev-parse HEAD^1)" --arg head "$(git rev-parse HEAD^2)" \
  '{number:928,state:"open",merged_at:null,base:{ref:"main",sha:$base},head:{sha:$head},labels:[{name:"aks-upgrade"}]}')
DETECTION_MODE=pr-preview BUILD_REASON=PullRequest SYSTEM_PULLREQUEST_PULLREQUESTNUMBER=928 \
  RESPONSE="$preview_mixed" check preview-mixed true ','

export ENVIRONMENT_COMPONENTS='[{"env":"sbox"},{"env":"aat"},{"env":"prod"}]'
export FINAL_ACTION=apply ACTION_PARAMETER=plan CLUSTER=All
summary=$(RUN_ALL=false TARGET_ENVS=',aat,prod,' SCOPE_REASON='Selected var-files.' bash "$summarizer")
for expected in 'Selection: changed environments only' '  SKIP: sbox' '  RUN:  aat' '  RUN:  prod' 'Effective action: apply; action parameter: plan; cluster: All' 'Apply stages: bootstrap -> smoke tests'; do
  if [[ "$summary" != *"$expected"* ]]; then
    printf 'Missing summary output: %s\n%s\n' "$expected" "$summary" >&2
    exit 1
  fi
done
preview_summary=$(PREVIEW=true RUN_ALL=false TARGET_ENVS=',aat,prod,' SCOPE_REASON='Selected var-files.' bash "$summarizer")
if [[ "$preview_summary" != *'Advisory PR preview'* || "$preview_summary" != *'This does not change the PR run.'* ]]; then
  printf 'Preview disclaimer missing:\n%s\n' "$preview_summary" >&2
  exit 1
fi
summary=$(RUN_ALL=true TARGET_ENVS=',' SCOPE_REASON='GitHub lookup failed.' bash "$summarizer")
if [[ "$summary" != *'Selection: all environments'* || "$summary" != *'Reason: GitHub lookup failed.'* ||
      "$summary" != *'  RUN:  sbox'* || "$summary" == *'  SKIP:'* ]]; then
  printf 'Unexpected all-environments summary:\n%s\n' "$summary" >&2
  exit 1
fi
if ENVIRONMENT_COMPONENTS='invalid' RUN_ALL=true TARGET_ENVS=',' SCOPE_REASON=test bash "$summarizer" >/dev/null 2>&1; then
  echo "Invalid environment configuration unexpectedly produced a summary" >&2
  exit 1
fi
if RUN_ALL=false TARGET_ENVS=',unknown,' SCOPE_REASON=test bash "$summarizer" >/dev/null 2>&1; then
  echo "Unknown selected environment unexpectedly produced a summary" >&2
  exit 1
fi
echo "Merge environment selection regression checks passed"
