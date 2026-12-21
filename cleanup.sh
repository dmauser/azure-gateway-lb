#!/usr/bin/env bash
# cleanup.sh — delete everything deploy.azcli created (both resource groups).
# Uses the same RG_CONSUMER / RG_PROVIDER overrides as deploy.azcli, plus
# RG_CONSUMER2 for the second consumer from Challenge 7.
set -euo pipefail

command -v az >/dev/null 2>&1 || { echo "ERROR: Azure CLI (az) not found." >&2; exit 1; }
az account show >/dev/null 2>&1 || { echo "ERROR: Run 'az login' first." >&2; exit 1; }

RG_CONSUMER="${RG_CONSUMER:-glb-consumer-rg}"
RG_PROVIDER="${RG_PROVIDER:-glb-provider-rg}"
RG_CONSUMER2="${RG_CONSUMER2:-glb-consumer2-rg}"

found=()
for rg in "$RG_CONSUMER" "$RG_PROVIDER" "$RG_CONSUMER2"; do
  if [[ "$(az group exists -n "$rg" | tr -d '\r')" == "true" ]]; then found+=("$rg"); fi
done
if [[ ${#found[@]} -eq 0 ]]; then
  echo "Nothing to delete: none of $RG_CONSUMER, $RG_PROVIDER, $RG_CONSUMER2 exists."
  exit 0
fi

echo "Subscription: $(az account show --query name -o tsv | tr -d '\r')"
echo "This deletes these resource groups and everything in them:"
printf '  %s\n' "${found[@]}"
read -r -p "Type y to continue: " answer
[[ "$answer" == "y" ]] || { echo "Cancelled."; exit 0; }

for rg in "${found[@]}"; do
  az group delete -n "$rg" --yes --no-wait
  echo "Deleting $rg (runs in the background)."
done
echo "Check progress with: az group list --query \"[?starts_with(name,'glb-')].{name:name,state:properties.provisioningState}\" -o table"
