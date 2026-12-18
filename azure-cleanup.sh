#!/usr/bin/env bash
# iso2cloud - remove everything azure-deploy.sh created (one resource group),
# so nothing keeps costing money after the demo.
set -uo pipefail
RG=iso2cloud-rg
echo "This deletes the Azure resource group '$RG' and everything in it"
echo "(VM, disks, image, network, public IP) from subscription: $(az account show --query name -o tsv)"
read -r -p "Type yes to continue: " ANSWER
[ "$ANSWER" = "yes" ] || { echo "Cancelled."; exit 1; }
az group delete -n "$RG" --yes
echo "Done."
