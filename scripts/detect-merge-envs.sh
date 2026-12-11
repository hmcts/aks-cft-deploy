#!/usr/bin/env bash
set -u

run_all=true
targets=","
reason="Environment selection was not determined."

fallback() {
  reason="$1"
  echo "$reason"
}

api_get() {
  curl --fail --silent --show-error --max-time 30 \
    -H "Accept: application/vnd.github+json" \
    -H "Authorization: Bearer ${GITHUB_TOKEN}" \
    -H "X-GitHub-Api-Version: 2022-11-28" "$1"
}

detect_scope() {
  local repo sha response count parent_count diff_file file env_name
  local environments pr_number details base_sha expected_files page page_count found seen cursor steps parent directory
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
  if [[ "${BUILD_REASON:-}" != IndividualCI || "${BUILD_SOURCEBRANCH:-}" != refs/heads/main ]]; then
    fallback "Not an individual main CI build; retaining all environments."
    return
  fi
  if [[ ! "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] ||
     [[ ! "$sha" =~ ^[a-fA-F0-9]{40}$ ]] ||
     [[ -z "${GITHUB_TOKEN:-}" || "${GITHUB_TOKEN:-}" == '$(github-api-token)' ]]; then
    fallback "Repository, commit SHA, or GitHub token is unavailable; retaining all environments."
    return
  fi

  if ! response=$(api_get "https://api.github.com/repos/${repo}/commits/${sha}/pulls?per_page=100"); then
    fallback "GitHub PR lookup failed; retaining all environments."
    return
  fi
  if ! count=$(jq -er 'if type == "array" then length else error("not an array") end' <<< "$response" 2>/dev/null); then
    fallback "GitHub PR response is invalid; retaining all environments."
    return
  fi
  if [[ "$count" != 1 ]] || ! jq -e --arg sha "$sha" '
      .[0] | .state == "closed" and .merged_at != null and
      .base.ref == "main" and .merge_commit_sha == $sha and
      (.labels | type == "array" and all(.[]; (.name | type) == "string"))
    ' <<< "$response" >/dev/null 2>&1; then
    fallback "Missing, ambiguous, or unmatched merged PR; retaining all environments."
    return
  fi
  if ! jq -e '.[0].labels | any(.[]; .name == "aks-upgrade")' <<< "$response" >/dev/null; then
    fallback "Merged PR has no aks-upgrade label; retaining all environments."
    return
  fi
  if ! pr_number=$(jq -er '.[0].number | select(type == "number" and . > 0 and floor == .)' <<< "$response" 2>/dev/null) ||
     ! details=$(api_get "https://api.github.com/repos/${repo}/pulls/${pr_number}") ||
     ! jq -e --arg sha "$sha" --argjson number "$pr_number" '
       .number == $number and .state == "closed" and .merged_at != null and
       .merge_commit_sha == $sha and .base.ref == "main" and
       (.base.sha | type == "string" and test("^[a-fA-F0-9]{40}$")) and
       (.changed_files | type == "number" and . > 0 and . < 3000 and floor == .)
     ' <<< "$details" >/dev/null 2>&1; then
    fallback "Merged PR details are unavailable or incomplete; retaining all environments."
    return
  fi
  base_sha=$(jq -r '.base.sha' <<< "$details")
  expected_files=$(jq -r '.changed_files' <<< "$details")
  if [[ "$base_sha" == "$sha" ]]; then
    fallback "Cannot verify the complete merged PR history; retaining all environments."
    return
  fi

  if ! environments=$(jq -er '
    if type != "array" or length == 0 then error("invalid configuration") else
      . as $components |
      map(.env) as $names |
      if all($components[]; (.env | type == "string" and test("^[a-z0-9_-]+$"))) and
         (($names | unique | length) == ($names | length)) and
         (($names | index("sbox")) != null) and
         all($components[];
           if .env == "sbox" then (.dependsOn == null or .dependsOn == "")
           else .dependsOn as $parent |
             ($parent | type == "string") and
             (($names | index($parent)) != null) and
             ($parent == "sbox" or any($components[]; .env == $parent and .dependsOn == "sbox"))
           end)
      then "," + ($names | join(",")) + "," else error("unsupported configuration") end
    end
  ' <<< "${ENVIRONMENT_COMPONENTS:-}" 2>/dev/null); then
    fallback "Environment dependency configuration is unrecognised; retaining all environments."
    return
  fi
  if ! git rev-parse --verify "${sha}^{commit}" >/dev/null 2>&1 ||
     ! parent_count=$(git rev-list --parents -n 1 "$sha") ||
     [[ "$parent_count" != "$sha "* ]]; then
    fallback "Build commit or its parent is unavailable; retaining all environments."
    return
  fi
  read -r -a parents <<< "$parent_count"
  if (( ${#parents[@]} < 2 || ${#parents[@]} > 3 )); then
    fallback "Unexpected commit parent count; retaining all environments."
    return
  fi
  if ! diff_file=$(mktemp); then
    fallback "Cannot create diff file; retaining all environments."
    return
  fi
  if ! git ls-tree -r --name-only -z "$sha" -- environments/aks environments/aks-mis \
       environments/managed-identity environments/network-rg environments/network > "$diff_file"; then
    fallback "Cannot inspect environment var-files; retaining all environments."
    rm -f "$diff_file"
    return
  fi
  while IFS= read -r -d '' file; do
    if [[ "$file" == *.tfvars ]]; then
      if [[ ! "$file" =~ ^environments/(aks|aks-mis|managed-identity|network-rg|network)/([a-z0-9_-]+)\.tfvars$ ]] ||
         [[ "$environments" != *",${BASH_REMATCH[2]},"* ]]; then
        fallback "Environment var-files do not match pipeline configuration; retaining all environments."
        rm -f "$diff_file"
        return
      fi
    fi
  done < "$diff_file"
  for directory in aks aks-mis managed-identity network-rg network; do
    while IFS= read -r env_name; do
      if [[ "$(git cat-file -t "${sha}:environments/${directory}/${env_name}.tfvars" 2>/dev/null)" != blob ]]; then
        fallback "Environment var-files do not match pipeline configuration; retaining all environments."
        rm -f "$diff_file"
        return
      fi
    done < <(jq -r '.[].env' <<< "$ENVIRONMENT_COMPONENTS")
  done

  seen=$'\n'
  page=1
  found=0
  while (( found < expected_files )); do
    if ! response=$(api_get "https://api.github.com/repos/${repo}/pulls/${pr_number}/files?per_page=100&page=${page}") ||
       ! page_count=$(jq -er 'if type == "array" then length else error("invalid files") end' <<< "$response" 2>/dev/null) ||
       (( page_count == 0 || page_count > 100 || found + page_count > expected_files )) ||
       ! jq -e 'all(.[]; (.filename | type == "string") and (.status == "added" or .status == "modified"))' <<< "$response" >/dev/null 2>&1; then
      fallback "PR changed files are unavailable or incomplete; retaining all environments."
      rm -f "$diff_file"
      return
    fi
    while IFS= read -r -d '' file; do
      if [[ ! "$file" =~ ^environments/(aks|aks-mis|managed-identity|network-rg|network)/([a-z0-9_-]+)\.tfvars$ ]] ||
         [[ "$environments" != *",${BASH_REMATCH[2]},"* ]] ||
         [[ "$seen" == *$'\n'"$file"$'\n'* ]] ||
         ! git cat-file -e "${sha}:${file}" 2>/dev/null; then
        printf 'Unrecognised PR change: %q\n' "$file"
        fallback "PR changes are not limited to recognised environment var-files; retaining all environments."
        rm -f "$diff_file"
        return
      fi
      env_name="${BASH_REMATCH[2]}"
      seen+="${file}"$'\n'
      if [[ "$targets" != *",${env_name},"* ]]; then
        targets+="${env_name},"
      fi
    done < <(jq -j '.[] | .filename, "\u0000"' <<< "$response")
    found=$((found + page_count))
    page=$((page + 1))
  done

  # Include every first-parent change since the PR base, including rebased commits.
  cursor="$sha"
  steps=0
  while [[ "$cursor" != "$base_sha" ]]; do
    steps=$((steps + 1))
    if (( steps > 500 )) ||
       ! parent_count=$(git rev-list --parents -n 1 "$cursor") ||
       [[ "$parent_count" != "$cursor "* ]]; then
      fallback "Cannot verify the complete merged PR history; retaining all environments."
      rm -f "$diff_file"
      return
    fi
    read -r -a parents <<< "$parent_count"
    parent="${parents[1]}"
    if ! git diff --no-renames --name-only -z "$parent" "$cursor" -- > "$diff_file"; then
      fallback "Cannot inspect merged changes; retaining all environments."
      rm -f "$diff_file"
      return
    fi
    while IFS= read -r -d '' file; do
      if [[ "$seen" != *$'\n'"$file"$'\n'* ]]; then
        printf 'Unverified merged change: %q\n' "$file"
        fallback "Merged history includes changes outside the PR file list; retaining all environments."
        rm -f "$diff_file"
        return
      fi
    done < "$diff_file"
    cursor="$parent"
  done
  rm -f "$diff_file"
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
