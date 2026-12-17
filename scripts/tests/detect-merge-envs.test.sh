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
for url in "$@"; do :; done
case "$url" in
  */pulls/928/files*page=2) printf '%s' "${FILES_PAGE_2:-[]}" ;;
  */pulls/928/files*) printf '%s' "$FILES_RESPONSE" ;;
  */pulls/928) printf '%s' "$DETAIL_RESPONSE" ;;
  *) printf '%s' "$RESPONSE" ;;
esac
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
mkdir -p components
for component in aks aks-mis managed-identity network-rg network; do
  mkdir -p "environments/$component"
  for environment in sbox preview demo ithc ptlsbox perftest aat ptl prod; do
    printf 'initial\n' > "environments/$component/$environment.tfvars"
  done
done
printf 'initial\n' > components/main.tf
git add .
git commit -qm initial

export PATH="$fixture/bin:$PATH" BUILD_REPOSITORY_NAME=hmcts/aks-cft-deploy
export BUILD_SOURCEBRANCH=refs/heads/main BUILD_REASON=IndividualCI GITHUB_TOKEN=test-token
export ENVIRONMENT_COMPONENTS='[{"env":"sbox"},{"env":"preview","dependsOn":"sbox"},{"env":"demo","dependsOn":"sbox"},{"env":"ithc","dependsOn":"sbox"},{"env":"ptlsbox","dependsOn":"sbox"},{"env":"perftest","dependsOn":"sbox"},{"env":"aat","dependsOn":"sbox"},{"env":"ptl","dependsOn":"ptlsbox"},{"env":"prod","dependsOn":"aat"}]'

response() {
  local base
  base=$(git rev-parse HEAD^1)
  RESPONSE=$(jq -cn --arg sha "$BUILD_SOURCEVERSION" --arg label "$1" \
    '[{number:928,state:"closed", merged_at:"2026-01-01", base:{ref:"main"}, merge_commit_sha:$sha, labels:[{name:$label}]}]')
  FILES_RESPONSE=$(git diff --no-renames --name-status HEAD^1 HEAD | jq -Rsc '
    split("\n") | map(select(length > 0) | split("\t") |
      {filename:.[1], status:(if .[0] == "D" then "removed" elif .[0] == "A" then "added" else "modified" end)})')
  DETAIL_RESPONSE=$(jq -cn --arg sha "$BUILD_SOURCEVERSION" --arg base "$base" --argjson files "$(jq length <<< "$FILES_RESPONSE")" \
    '{number:928,state:"closed",merged_at:"2026-01-01",base:{ref:"main",sha:$base},merge_commit_sha:$sha,changed_files:$files}')
  export RESPONSE FILES_RESPONSE DETAIL_RESPONSE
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
DETAIL_RESPONSE='invalid' check invalid-details true ','
FILES_RESPONSE='invalid' check invalid-files true ','
DETAIL_RESPONSE=$(jq -c '.changed_files = 2' <<< "$DETAIL_RESPONSE") check incomplete-files true ','
DETAIL_RESPONSE=$(jq -c '.base.sha = .merge_commit_sha' <<< "$DETAIL_RESPONSE") check invalid-base true ','
FILES_RESPONSE=$(jq -c '.[0].status = "renamed"' <<< "$FILES_RESPONSE") check renamed-file true ','
DIFF_FAIL=true check diff-failure true ','
RESPONSE='[]' check missing-pr true ','
RESPONSE='[{},{}]' check ambiguous-pr true ','
RESPONSE='invalid' check invalid-response true ','
BUILD_REASON=BatchedCI check batched true ',' 'Batched CI can contain multiple changes; retaining all environments.'
BUILD_REASON=Schedule check scheduled true ',' 'Scheduled builds do not use merge selection; retaining all environments.'
GITHUB_TOKEN='' check missing-token true ','
ENVIRONMENT_COMPONENTS='[{"env":"sbox"}]' check unknown-environment true ','
ENVIRONMENT_COMPONENTS=$(jq -c 'map(if .env == "prod" then .dependsOn = "missing" else . end)' <<< "$ENVIRONMENT_COMPONENTS") check changed-dependencies true ','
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

git show HEAD^:environments/aks/aat.tfvars > environments/aks/aat.tfvars
git add environments/aks/aat.tfvars && git commit -qm restore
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

rebase_base=$(git rev-parse HEAD)
printf 'earlier change\n' >> components/main.tf
git add . && git commit -qm rebase-shared
printf 'later change\n' >> environments/network/prod.tfvars
git add . && git commit -qm rebase-prod
BUILD_SOURCEVERSION=$(git rev-parse HEAD)
response aks-upgrade
FILES_RESPONSE=$(jq -cn '[{filename:"components/main.tf",status:"modified"},{filename:"environments/network/prod.tfvars",status:"modified"}]')
DETAIL_RESPONSE=$(jq -c --arg base "$rebase_base" '.base.sha = $base | .changed_files = 2' <<< "$DETAIL_RESPONSE")
check rebased-shared true ','

rebase_base=$(git rev-parse HEAD)
printf 'earlier change\n' >> environments/aks/aat.tfvars
git add . && git commit -qm rebase-aat
printf 'later change\n' >> environments/network/prod.tfvars
git add . && git commit -qm rebase-prod-only
BUILD_SOURCEVERSION=$(git rev-parse HEAD)
response aks-upgrade
FILES_RESPONSE=$(jq -cn '[{filename:"environments/aks/aat.tfvars",status:"modified"},{filename:"environments/network/prod.tfvars",status:"modified"}]')
DETAIL_RESPONSE=$(jq -c --arg base "$rebase_base" '.base.sha = $base | .changed_files = 2' <<< "$DETAIL_RESPONSE")
check rebased-multiple false ',aat,prod,'
FILES_RESPONSE=$(jq -cn '[{filename:"environments/network/prod.tfvars",status:"modified"}]')
DETAIL_RESPONSE=$(jq -c '.changed_files = 1' <<< "$DETAIL_RESPONSE")
check incomplete-pr-scope true ','

rebase_base=$(git rev-parse HEAD)
printf 'temporary change\n' >> components/main.tf
printf 'temporary change\n' >> environments/aks/aat.tfvars
git add . && git commit -qm temporary-changes
git show "${rebase_base}:components/main.tf" > components/main.tf
git show "${rebase_base}:environments/aks/aat.tfvars" > environments/aks/aat.tfvars
printf 'final change\n' >> environments/network/prod.tfvars
git add . && git commit -qm revert-temporary-changes
BUILD_SOURCEVERSION=$(git rev-parse HEAD)
response aks-upgrade
FILES_RESPONSE=$(jq -cn '[{filename:"environments/network/prod.tfvars",status:"modified"}]')
DETAIL_RESPONSE=$(jq -c --arg base "$rebase_base" '.base.sha = $base | .changed_files = 1' <<< "$DETAIL_RESPONSE")
check reverted-intermediate-changes false ',prod,'
FILES_RESPONSE=$(jq -cn '[{filename:"environments/aks/aat.tfvars",status:"modified"},{filename:"environments/network/prod.tfvars",status:"modified"}]')
DETAIL_RESPONSE=$(jq -c '.changed_files = 2' <<< "$DETAIL_RESPONSE")
check selection-uses-final-diff false ',prod,'
unrelated_base=$(printf 'unrelated\n' | git commit-tree 'HEAD^{tree}')
DETAIL_RESPONSE=$(jq -c --arg base "$unrelated_base" '.base.sha = $base' <<< "$DETAIL_RESPONSE") \
  check unrelated-base true ',' 'Cannot verify the final merged changes; retaining all environments.'

git commit -qm no-final-changes --allow-empty
BUILD_SOURCEVERSION=$(git rev-parse HEAD)
response aks-upgrade
FILES_RESPONSE=$(jq -cn '[{filename:"environments/network/prod.tfvars",status:"modified"}]')
DETAIL_RESPONSE=$(jq -c '.changed_files = 1' <<< "$DETAIL_RESPONSE")
check empty-final-diff true ',' 'Final merged changes are empty; retaining all environments.'

for component in aks aks-mis managed-identity network-rg network; do
  printf 'initial\n' > "environments/$component/qa.tfvars"
done
git add environments && git commit -qm add-qa
ENVIRONMENT_COMPONENTS=$(jq -c '. + [{"env":"qa","dependsOn":"aat"}]' <<< "$ENVIRONMENT_COMPONENTS")
printf 'changed\n' >> environments/aks/qa.tfvars
git add . && git commit -qm qa
BUILD_SOURCEVERSION=$(git rev-parse HEAD)
response aks-upgrade
check dynamically-configured-environment false ',qa,'
ENVIRONMENT_COMPONENTS=$(jq -c 'map(select(.env != "qa"))' <<< "$ENVIRONMENT_COMPONENTS") check unconfigured-var-files true ','

expected_targets=","
for ((i = 0; i < 21; i++)); do
  printf -v environment 'extra%02d' "$i"
  ENVIRONMENT_COMPONENTS=$(jq -c --arg env "$environment" '. + [{env:$env,dependsOn:"sbox"}]' <<< "$ENVIRONMENT_COMPONENTS")
  expected_targets+="${environment},"
  for component in aks aks-mis managed-identity network-rg network; do
    printf 'initial\n' > "environments/$component/$environment.tfvars"
  done
done
git add environments && git commit -qm add-extra-environments
for ((i = 0; i < 21; i++)); do
  printf -v environment 'extra%02d' "$i"
  for component in aks aks-mis managed-identity network-rg network; do
    printf 'changed\n' >> "environments/$component/$environment.tfvars"
  done
done
git add environments && git commit -qm many-files
BUILD_SOURCEVERSION=$(git rev-parse HEAD)
response aks-upgrade
export FILES_PAGE_2
FILES_PAGE_2=$(jq -c '.[100:]' <<< "$FILES_RESPONSE")
FILES_RESPONSE=$(jq -c '.[0:100]' <<< "$FILES_RESPONSE")
check paginated-pr false "$expected_targets"
FILES_PAGE_2='[]' check incomplete-second-page true ','

export ENVIRONMENT_COMPONENTS='[{"env":"sbox"},{"env":"aat"},{"env":"prod"}]'
export FINAL_ACTION=apply ACTION_PARAMETER=plan CLUSTER=All
summary=$(RUN_ALL=false TARGET_ENVS=',aat,prod,' SCOPE_REASON='Selected var-files.' bash "$summarizer")
for expected in 'Selection: changed environments only' '  SKIP: sbox' '  RUN:  aat' '  RUN:  prod' 'Effective action: apply; action parameter: plan; cluster: All' 'Apply stages: bootstrap -> smoke tests'; do
  if [[ "$summary" != *"$expected"* ]]; then
    printf 'Missing summary output: %s\n%s\n' "$expected" "$summary" >&2
    exit 1
  fi
done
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
