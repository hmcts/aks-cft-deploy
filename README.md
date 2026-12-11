# cft-aks-deploy

Terraform code to deploy CFT AKS Cluster and underlying infrastructure.

## Post-deployment smoke tests

After bootstrap, the apply pipeline runs `scripts/pipeline-smoke-test.sh` against the environment's plum endpoint. It checks that:

- HTTP `/` returns `301` with a `Location` header pointing to the same host over HTTPS.
- HTTPS `/health` returns a 2xx response with JSON `"status": "UP"`.
- HTTPS `/` returns `200`.

The HTTPS checks follow redirects. Each request has a 30-second timeout. The script runs all three checks, returns a non-zero exit code if any fail, and writes JUnit results. The pipeline publishes those results. A failure prevents dependent stages from proceeding.

These are endpoint checks. They do not verify the health of every cluster component.

### Run the tests locally

The scripts require Bash and `jq`. The live smoke test also requires `curl`.

Run the regression tests from the repository root:

```bash
bash scripts/tests/pipeline-smoke-test.test.sh
```

These tests supply fixture values for `APP_NAME`, `TEST_URL` and `JUNIT_OUTPUT_PATH`. They use a stub for `curl`, so they do not contact an endpoint. They check successful responses, incorrect redirects and status codes, invalid health responses, a connection failure, and missing inputs. The pipeline also runs them during PR prechecks.

To check the live CFT sandbox endpoint, run:

```bash
REPORT="$(mktemp "${TMPDIR:-/tmp}/cft-smoke.XXXXXX")"
APP_NAME=plum TEST_URL=plum.sandbox.platform.hmcts.net \
  JUNIT_OUTPUT_PATH="$REPORT" bash scripts/pipeline-smoke-test.sh
echo "JUnit report: $REPORT"
```

Set `TEST_URL` to a different host without a scheme or trailing slash to test another environment. The command makes HTTP requests; it does not change Azure resources. It does not validate the Azure pipeline configuration.

## AKS upgrades

Follow the [AKS upgrade runbook](https://hmcts.github.io/ops-runbooks/aks/upgrading-aks-clusters.html).
Run Pluto checks locally before upgrading clusters through Azure Portal. After each upgrade completes, raise a PR to make the code match, then run the environment deployment pipeline to reconcile Terraform state.

Updatecli and Pluto no longer run as GitHub Actions workflows in this repository. The files under `updatecli/` are retained for reference and are not invoked by CI.

## Pipeline trigger and manual validation rules

PR auto-runs are intentionally path-filtered to reduce noise and cost. Only changes under the paths configured in pipeline trigger rules will auto-start a PR pipeline.

If your PR changes code outside those paths but still needs validation, run pipeline manually and choose required parameters.

Use manual runs when testing:

1) Shared scripts or docs that influence operator behavior but do not match PR trigger paths.
2) Non-functional changes that still require confidence checks before merge.
3) Targeted cluster execution for validation using the cluster parameter.

PR environment detection now fails fast. If target branch fetch or git checkout detection fails, PreCheck fails immediately instead of silently running sbox-only.

### Opt-in AKS upgrade scope on main

Individual CI builds on `main` normally deploy all environments. To limit an AKS upgrade to changed environments, label its PR `aks-upgrade` before merging. The PR must change only recognised `environments/<component>/<environment>.tfvars` files. PreCheck checks the merged PR's complete file list against the final changes from the PR base to the build commit. Changes made and reverted in intermediate commits do not affect selection. Each selected environment still runs its full deployment, bootstrap, smoke tests and approvals.

PreCheck runs all environments if the label is absent, any other file changed, a var-file was removed, configured environments and var-files do not match, or the PR, GitHub API or change scope cannot be verified. Supported dependencies have `sbox` as the root and at most two levels below it. If the PR base predates unrelated changes that remain in the final tree, those changes can also cause the all-environments fallback. Batched CI runs all environments because the build can include more than one change. PR and manual runs retain their existing selection rules. Run the detector regression checks with `bash scripts/tests/detect-merge-envs.test.sh`.

For automatic main runs, the early **Summarise main deployment scope** step lists the planned `RUN` and `SKIP` environments, the selection reason, action and cluster. This is a preview, not an approval gate: the pipeline continues unless it is cancelled or a later check fails.

#### Selection and deployment workflow

```mermaid
flowchart TD
    Start["Pipeline starts"] --> Reason{"Run type"}
    Reason -->|"PR"| PR["Existing PR environment detection"]
    Reason -->|"Manual"| Manual["Existing manual-run behaviour"]
    Reason -->|"Batched CI on main"| All["Run all environments"]
    Reason -->|"Individual CI on main"| Lookup["PreCheck: look up build SHA on GitHub"]
    Reason -->|"Other runs"| Existing["Existing run behaviour"]

    Lookup --> PRMatch{"Exactly one matching<br/>merged PR to main?"}
    PRMatch -->|"No or API failure"| All
    PRMatch -->|"Yes"| Label{"PR has aks-upgrade label?"}
    Label -->|"No"| All
    Label -->|"Yes"| Config{"Expected environment<br/>dependencies available?"}
    Config -->|"No"| All
    Config -->|"Yes"| Changes["Inspect the complete PR file list"]
    Changes --> Scope{"Only recognised, existing<br/>environment var-files changed?"}
    Scope -->|"No, empty or uncertain"| All
    Scope -->|"Yes"| Final{"Final merged changes verifiable<br/>against the PR file list?"}
    Final -->|"No"| All
    Final -->|"Yes"| Selected["Select the changed environments"]

    All --> ForEach{"For each environment:<br/>selected to run?"}
    Selected --> ForEach
    ForEach -->|"No"| Skip["Skip environment"]
    ForEach -->|"Yes"| Dependencies{"Required selected<br/>predecessors succeeded?"}
    Dependencies -->|"No or cancelled"| Block["Do not start this environment"]
    Dependencies -->|"Yes; unselected predecessors may be skipped"| Check["Check clusters"]
    Check --> Genesis["Genesis"]
    Genesis --> Network["Network"]
    Network --> Identity["Managed identity"]
    Identity --> AKS["AKS and AKS managed identities"]
    AKS --> Apply{"Effective action is apply?"}
    Apply -->|"Yes"| Bootstrap["Bootstrap"]
    Bootstrap --> Smoke["Smoke tests"]
    Apply -->|"No"| Done["Plan complete"]
```

The diagram shows the main CI selection path. PR and manual runs use their existing paths. A failure in a selected environment's deployment chain stops its dependent stages. Existing approvals still apply.

The environment dependency graph is fixed when the pipeline is created. An arrow means the downstream environment waits for the upstream environment **if it is selected**. An unselected predecessor may be skipped for an opted-in upgrade.

```mermaid
flowchart LR
    sbox --> preview
    sbox --> demo
    sbox --> ithc
    sbox --> perftest
    sbox --> aat
    sbox --> ptlsbox
    aat --> prod
    ptlsbox --> ptl
    sbox -. "also checked" .-> prod
    sbox -. "also checked" .-> ptl
```

For example, a `prod`-only change skips `sbox` and `aat`. If both `aat` and `prod` are selected, `prod` waits for the required `aat` stages. If `sbox` and `prod` are selected but `aat` is not, `prod` still waits for the required `sbox` stages.

The pipeline uses the **action parameter** to choose how far cross-environment dependencies wait: `plan` waits through AKS, while `apply` also waits for bootstrap and smoke tests. Main CI sets the effective action to `apply`, even when the action parameter is `plan`.

## Agent pool selection

No implicit default pool is used. All stages now resolve pool from the agentPoolType parameter:

1) hosted -> vmImage from hostedVmImage variable.
2) self-hosted -> pool name from selfHostedAgentPool variable.

Purpose: keep behavior predictable across users and queues, and avoid accidental routing to a project/org default pool.

## Warning

When merging to this repo please check your plans for AKS version changes.

If you see a change similar to 1.34.X -> 1.34 this will bring the cluster into a failed state when applied as it rebuilds the nodes and the PDBs in the cluster will block this.

When applying with a change like this in the plan you will need to delete the PDBs with allowed disruptions set to 0 from the cluster as it applies.

## Following resources are being deployed in each stage of the pipeline

    1) Genesis
        a) Creates a resource group called "genesis-rg"
        b) Creates a KV and update access policy
        
    2) Network
        a) Creates a resource group
        b) Creates Vnet, subnets & route tables
        c) Peers with hub and vpn vnets
        d) Updates private DNS
        
    3) Managed Identity
        a) Configures relevant managed identities and permissions for AKS deployment

    3) Deploy AKS Clusters
        a) Builds AKS clusters (determines if 00 or 01/01 by parameter.cluster) with default linux node pool
        b) Adds additional windows node pool[Optional]
        
    4) Bootstrap
        a) Creates sshkeys for flux if required
        b) Implements RBAC
        c) Updates OIDC issuer URL in flux
        d) Install flux and helm operator
        e) Create neuvector azure file share
        f) Generate sealed secrets [optional]

## Scripts Information

As CFT is currently configured via ARM templates and an active solution, some additional scripts have been created to assist with moving from ARM to Terraform

    1) scripts/key-vault-copy-filedownload.sh - Copies KeyVault secrets from currently used cft KeyVault to new KeyVault that is mentioned in Genesis stage 

    2)  scripts/postgresql-add-new-subnets.sh - Assigns the new aks00/01 subnets to all relevant postgresql databases for the specific environment, such as perftest, aat etc. 
    - Some logic built into script
      - If connection security has no subnets, it doesn't add these subnets - most likely been upgraded to v11 which uses private endpoints
      - Checks if either of the subnets have been deployed already, as part of migration process is to update hmcts/cnp-database-subnet-whitelisting repo
