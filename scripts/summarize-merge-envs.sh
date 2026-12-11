#!/usr/bin/env bash
set -u

if ! environments=$(jq -er '
  if type == "array" and length > 0 and
     all(.[]; (.env | type == "string" and test("^[a-z0-9_-]+$")))
  then .[].env else error("invalid environment configuration") end
' <<< "${ENVIRONMENT_COMPONENTS:-}" 2>/dev/null); then
  echo "##vso[task.logissue type=warning]Cannot summarise the environment configuration."
  exit 1
fi

if [[ "${RUN_ALL:-}" != true && "${RUN_ALL:-}" != false ]] ||
   [[ -z "${SCOPE_REASON:-}" ]] ||
   [[ "${RUN_ALL:-}" == true && "${TARGET_ENVS:-}" != "," ]] ||
   [[ "${RUN_ALL:-}" == false && ! "${TARGET_ENVS:-}" =~ ^,([a-z0-9_-]+,)+$ ]]; then
  echo "##vso[task.logissue type=warning]Cannot summarise the environment selection outputs."
  exit 1
fi

if [[ "$RUN_ALL" == false ]]; then
  IFS=',' read -r -a targets <<< "${TARGET_ENVS#,}"
  for target in "${targets[@]}"; do
    if ! grep -Fxq -- "$target" <<< "$environments"; then
      echo "##vso[task.logissue type=warning]A selected environment is missing from the pipeline configuration."
      exit 1
    fi
  done
fi

if [[ "${PREVIEW:-}" == true ]]; then
  echo "=== Advisory PR preview of a future main run ==="
  echo "This does not change the PR run. The merge, label, build type and parameters may change."
else
  echo "=== Planned main pipeline scope ==="
fi
echo "Reason: $SCOPE_REASON"
echo "Effective action: ${FINAL_ACTION:-unknown}; action parameter: ${ACTION_PARAMETER:-unknown}; cluster: ${CLUSTER:-unknown}"
if [[ "$RUN_ALL" == true ]]; then
  echo "Selection: all environments"
else
  echo "Selection: changed environments only"
fi

while IFS= read -r environment; do
  if [[ "$RUN_ALL" == true || "$TARGET_ENVS" == *",${environment},"* ]]; then
    echo "  RUN:  $environment"
  else
    echo "  SKIP: $environment"
  fi
done <<< "$environments"

echo "Stages: cluster check -> Genesis -> network -> managed identity -> AKS"
if [[ "${FINAL_ACTION:-}" == apply ]]; then
  echo "Apply stages: bootstrap -> smoke tests"
fi
echo "Selected environments use their existing deployment stages and approvals."
echo "Later failures, cancellations or approvals may prevent stages from running."
