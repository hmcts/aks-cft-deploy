#!/usr/bin/env bash
set -u

run_all=true
targets=","

detect_scope() {
  local repo sha response count parent_count diff_file file env_name pair expected_parent
  repo="${BUILD_REPOSITORY_NAME:-}"
  sha="${BUILD_SOURCEVERSION:-}"

  if [[ "${BUILD_REASON:-}" != IndividualCI || "${BUILD_SOURCEBRANCH:-}" != refs/heads/main ]]; then
    echo "Not an individual main CI build; retaining all environments."
    return
  fi
  if [[ ! "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] ||
     [[ ! "$sha" =~ ^[a-fA-F0-9]{40}$ ]] ||
     [[ -z "${GITHUB_TOKEN:-}" || "${GITHUB_TOKEN:-}" == '$(github-api-token)' ]]; then
    echo "Repository, commit SHA, or GitHub token is unavailable; retaining all environments."
    return
  fi

  if ! response=$(curl --fail --silent --show-error --max-time 30 \
    -H "Accept: application/vnd.github+json" \
    -H "Authorization: Bearer ${GITHUB_TOKEN}" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    "https://api.github.com/repos/${repo}/commits/${sha}/pulls?per_page=100"); then
    echo "GitHub PR lookup failed; retaining all environments."
    return
  fi
  if ! count=$(jq -er 'if type == "array" then length else error("not an array") end' <<< "$response" 2>/dev/null); then
    echo "GitHub PR response is invalid; retaining all environments."
    return
  fi
  if [[ "$count" != 1 ]] || ! jq -e --arg sha "$sha" '
      .[0] | .state == "closed" and .merged_at != null and
      .base.ref == "main" and .merge_commit_sha == $sha and
      (.labels | type == "array" and all(.[]; (.name | type) == "string"))
    ' <<< "$response" >/dev/null 2>&1; then
    echo "Missing, ambiguous, or unmatched merged PR; retaining all environments."
    return
  fi
  if ! jq -e '.[0].labels | any(.[]; .name == "aks-upgrade")' <<< "$response" >/dev/null; then
    echo "Merged PR has no aks-upgrade label; retaining all environments."
    return
  fi
  if [[ "$(printenv SELECTABLE_sbox 2>/dev/null)" != true ]]; then
    echo "Environment dependency configuration is unrecognised; retaining all environments."
    return
  fi
  for pair in preview:sbox demo:sbox ithc:sbox ptlsbox:sbox perftest:sbox aat:sbox ptl:ptlsbox prod:aat; do
    env_name="${pair%%:*}"
    expected_parent="${pair#*:}"
    if [[ "$(printenv "SELECTABLE_${env_name}" 2>/dev/null)" != true ||
          "$(printenv "PARENT_${env_name}" 2>/dev/null)" != "$expected_parent" ]]; then
      echo "Environment dependency configuration is unrecognised; retaining all environments."
      return
    fi
  done
  if ! git rev-parse --verify "${sha}^{commit}" >/dev/null 2>&1 ||
     ! parent_count=$(git rev-list --parents -n 1 "$sha") ||
     [[ "$parent_count" != "$sha "* ]]; then
    echo "Build commit or its parent is unavailable; retaining all environments."
    return
  fi
  # A merge or squash commit is safe to compare to its first parent; reject octopus merges.
  read -r -a parents <<< "$parent_count"
  if (( ${#parents[@]} < 2 || ${#parents[@]} > 3 )); then
    echo "Unexpected commit parent count; retaining all environments."
    return
  fi
  if ! diff_file=$(mktemp); then
    echo "Cannot create diff file; retaining all environments."
    return
  fi
  if ! git diff --no-renames --name-only -z "${sha}^1" "$sha" -- > "$diff_file"; then
    echo "Cannot inspect merged changes; retaining all environments."
    rm -f "$diff_file"
    return
  fi
  while IFS= read -r -d '' file; do
    if [[ ! "$file" =~ ^environments/(aks|aks-mis|managed-identity|network-rg|network)/([a-z0-9_-]+)\.tfvars$ ]]; then
      echo "Change outside recognised environment var-files; retaining all environments."
      rm -f "$diff_file"
      return
    fi
    env_name="${BASH_REMATCH[2]}"
    if [[ ! "$env_name" =~ ^(sbox|preview|demo|ithc|ptlsbox|perftest|aat|ptl|prod)$ ]] ||
       [[ "$(printenv "SELECTABLE_${env_name}" 2>/dev/null)" != true ]] ||
       ! git cat-file -e "${sha}:${file}" 2>/dev/null; then
      echo "Unrecognised environment or removed var-file; retaining all environments."
      rm -f "$diff_file"
      return
    fi
    if [[ "$targets" != *",${env_name},"* ]]; then
      targets+="${env_name},"
    fi
  done < "$diff_file"
  rm -f "$diff_file"
  if [[ "$targets" == "," ]]; then
    echo "Merged changes are empty; retaining all environments."
    return
  fi
  run_all=false
  echo "aks-upgrade var-file changes select: $targets"
}

detect_scope
if [[ "$run_all" == true ]]; then
  targets=","
fi
echo "##vso[task.setvariable variable=mergeRunAllEnvs;isOutput=true]${run_all}"
echo "##vso[task.setvariable variable=mergeTargetEnvs;isOutput=true]${targets}"
