#!/usr/bin/env bash
# Delete the entire resource group. Irreversible.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "${SCRIPT_DIR}/env.sh"
read -rp "Delete resource group ${RG}? (yes/NO) " ans
[ "$ans" = "yes" ] || { echo "Aborted."; exit 1; }
az group delete -n "${RG}" --yes --no-wait
echo "Delete initiated. Track with: az group show -n ${RG}"
