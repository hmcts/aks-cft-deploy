#!/usr/bin/env bash
set -u

run_all=true
targets=","
reason="Environment selection was not determined."

fallback() {
  reason="$1"
  echo "$reason"
}

detect_scope() {
  local repo sha response count parent_count diff_file file env_name pair expected_parent api_path
  local mode="${DETECTION_MODE:-merge}" pr_number="${SYSTEM_PULLREQUEST_PULLREQUESTNUMBER:-}"
  repo="${BUILD_REPOSITORY_NAME:-}"
  sha="${BUILD_SOURCEVERSION:-}"

  if [[ "${BUILD_REASON:-}" == BatchedCI && "${BUILD_SOURCEBRANCH:-}" == refs/heads/main ]]; then
    fallback "Batched CI can contain multiple changes; retaining all environments."
    return
  fi
  if [[ "${BUILD_REASON:-}" == Schedule && "${BUILD_SOURCEBRANCH:-}" == refs/heads/main ]]; then
    fallback "Scheduled builds do not use merge selection; retaining all environments."
    return
  fi
  if [[ "$mode" == pr-preview && "${BUILD_REASON:-}" == PullRequest && "$pr_number" =~ ^[0-9]+$ ]]; then
    api_path="pulls/${pr_number}"
  elif [[ "$mode" == merge && "${BUILD_REASON:-}" == IndividualCI && "${BUILD_SOURCEBRANCH:-}" == refs/heads/main ]]; then
    api_path="commits/${sha}/pulls?per_page=100"
  else
    fallback "Not an individual main CI build; retaining all environments."
    return
  fi
  if [[ ! "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] ||
     [[ ! "$sha" =~ ^[a-fA-F0-9]{40}$ ]] ||
     [[ -z "${GITHUB_TOKEN:-}" || "${GITHUB_TOKEN:-}" == '$(github-api-token)' ]]; then
    fallback "Repository, commit SHA, or GitHub token is unavailable; retaining all environments."
    return
  fi

  if ! response=$(curl --fail --silent --show-error --max-time 30 \
    -H "Accept: application/vnd.github+json" \
    -H "Authorization: Bearer ${GITHUB_TOKEN}" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    "https://api.github.com/repos/${repo}/${api_path}"); then
    fallback "GitHub PR lookup failed; retaining all environments."
    return
  fi
  if [[ "$mode" == pr-preview ]]; then
    if ! response=$(jq -ce 'if type == "object" then [.] else error("not an object") end' <<< "$response" 2>/dev/null); then
      fallback "GitHub PR response is invalid; retaining all environments."
      return
    fi
  fi
  if ! count=$(jq -er 'if type == "array" then length else error("not an array") end' <<< "$response" 2>/dev/null); then
    fallback "GitHub PR response is invalid; retaining all environments."
    return
  fi
  if [[ "$mode" == pr-preview ]]; then
    if [[ "$count" != 1 ]] || ! jq -e --argjson number "$pr_number" '
      .[0] | .number == $number and .state == "open" and .merged_at == null and
      .base.ref == "main" and (.labels | type == "array" and all(.[]; (.name | type) == "string"))
    ' <<< "$response" >/dev/null 2>&1; then
      fallback "Open PR metadata is missing or invalid; retaining all environments."
      return
    fi
  elif [[ "$count" != 1 ]] || ! jq -e --arg sha "$sha" '
      .[0] | .state == "closed" and .merged_at != null and
      .base.ref == "main" and .merge_commit_sha == $sha and
      (.labels | type == "array" and all(.[]; (.name | type) == "string"))
    ' <<< "$response" >/dev/null 2>&1; then
    fallback "Missing, ambiguous, or unmatched merged PR; retaining all environments."
    return
  fi
  if ! jq -e '.[0].labels | any(.[]; .name == "aks-upgrade")' <<< "$response" >/dev/null; then
    if [[ "$mode" == pr-preview ]]; then
      fallback "PR has no aks-upgrade label; retaining all environments."
    else
      fallback "Merged PR has no aks-upgrade label; retaining all environments."
    fi
    return
  fi
  if [[ "$(printenv SELECTABLE_sbox 2>/dev/null)" != true ]]; then
    fallback "Environment dependency configuration is unrecognised; retaining all environments."
    return
  fi
  for pair in preview:sbox demo:sbox ithc:sbox ptlsbox:sbox perftest:sbox aat:sbox ptl:ptlsbox prod:aat; do
    env_name="${pair%%:*}"
    expected_parent="${pair#*:}"
    if [[ "$(printenv "SELECTABLE_${env_name}" 2>/dev/null)" != true ||
          "$(printenv "PARENT_${env_name}" 2>/dev/null)" != "$expected_parent" ]]; then
      fallback "Environment dependency configuration is unrecognised; retaining all environments."
      return
    fi
  done
  if ! git rev-parse --verify "${sha}^{commit}" >/dev/null 2>&1 ||
     ! parent_count=$(git rev-list --parents -n 1 "$sha") ||
     [[ "$parent_count" != "$sha "* ]]; then
    fallback "Build commit or its parent is unavailable; retaining all environments."
    return
  fi
  # A merge or squash commit is safe to compare to its first parent; reject octopus merges.
  read -r -a parents <<< "$parent_count"
  if (( ${#parents[@]} < 2 || ${#parents[@]} > 3 )); then
    fallback "Unexpected commit parent count; retaining all environments."
    return
  fi
  if [[ "$mode" == pr-preview ]] &&
     { (( ${#parents[@]} != 3 )) || ! jq -e --arg base "${parents[1]}" --arg head "${parents[2]:-}" '
       .[0].base.sha == $base and .[0].head.sha == $head
     ' <<< "$response" >/dev/null 2>&1; }; then
    fallback "PR checkout does not match the current base and head; retaining all environments."
    return
  fi
  if ! diff_file=$(mktemp); then
    fallback "Cannot create diff file; retaining all environments."
    return
  fi
  if ! git diff --no-renames --name-only -z "${sha}^1" "$sha" -- > "$diff_file"; then
    fallback "Cannot inspect merged changes; retaining all environments."
    rm -f "$diff_file"
    return
  fi
  while IFS= read -r -d '' file; do
    if [[ ! "$file" =~ ^environments/(aks|aks-mis|managed-identity|network-rg|network)/([a-z0-9_-]+)\.tfvars$ ]]; then
      printf 'Unexpected changed file: %q\n' "$file"
      fallback "Change outside recognised environment var-files; retaining all environments."
      rm -f "$diff_file"
      return
    fi
    env_name="${BASH_REMATCH[2]}"
    if [[ ! "$env_name" =~ ^(sbox|preview|demo|ithc|ptlsbox|perftest|aat|ptl|prod)$ ]] ||
       [[ "$(printenv "SELECTABLE_${env_name}" 2>/dev/null)" != true ]] ||
       ! git cat-file -e "${sha}:${file}" 2>/dev/null; then
      printf 'Unrecognised or removed var-file: %q\n' "$file"
      fallback "Unrecognised environment or removed var-file; retaining all environments."
      rm -f "$diff_file"
      return
    fi
    if [[ "$targets" != *",${env_name},"* ]]; then
      targets+="${env_name},"
    fi
  done < "$diff_file"
  rm -f "$diff_file"
  if [[ "$targets" == "," ]]; then
    fallback "Merged changes are empty; retaining all environments."
    return
  fi
  run_all=false
  reason="A labelled AKS upgrade changed only recognised environment var-files."
  echo "aks-upgrade var-file changes select: $targets"
}

detect_scope
if [[ "$run_all" == true ]]; then
  targets=","
fi
echo "##vso[task.setvariable variable=mergeRunAllEnvs;isOutput=true]${run_all}"
echo "##vso[task.setvariable variable=mergeTargetEnvs;isOutput=true]${targets}"
echo "##vso[task.setvariable variable=mergeScopeReason;isOutput=true]${reason}"
