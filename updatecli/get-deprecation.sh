#!/usr/bin/env bash

environment="$CURRENT_ITER_ENVIRONMENT"
aks_name=`yq ".environments.$environment.aks_name" ./updatecli/values.github-action.yaml`
aks_resource_group=`yq ".environments.$environment.aks_resource_group" ./updatecli/values.github-action.yaml`
aks_subscription=`yq ".environments.$environment.aks_subscription" ./updatecli/values.github-action.yaml`

kubelogin_version="v0.2.22"
if ! kubelogin --version 2>/dev/null | grep -Fq "$kubelogin_version"
then
    kubelogin_dir=$(mktemp -d) || exit 1
    trap 'rm -rf "$kubelogin_dir"' EXIT
    wget -q -O "$kubelogin_dir/kubelogin.zip" "https://github.com/Azure/kubelogin/releases/download/${kubelogin_version}/kubelogin-linux-amd64.zip" || exit 1
    unzip -q "$kubelogin_dir/kubelogin.zip" -d "$kubelogin_dir" || exit 1
    export PATH="$kubelogin_dir/bin/linux_amd64:$PATH"
fi

az account set -s "${aks_subscription}"

az aks get-credentials \
    --resource-group "${aks_resource_group}"\
    --name "${aks_name}"

# Must run every iteration (not just on first install) since each loop pass fetches a different cluster's kubeconfig
kubelogin convert-kubeconfig -l azurecli || exit 1

current_version=$(az aks show  --resource-group "${aks_resource_group}" --name "${aks_name}" | grep 'currentKubernetesVersion' | grep -Eo '[0-9].[0-9][0-9]')
aks_version=$(echo "$current_version + 0.01" | bc)

## Comment body
echo "## (${aks_name})"

echo '```'
pluto detect-helm -o wide --target-versions k8s=v${aks_version}
echo '```'

echo -e "\n---\n"
