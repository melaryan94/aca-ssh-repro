#!/usr/bin/env bash
# Repro of the customer's ACA-SSH-tunnel-to-SQL setup, in Central US.
# Uses Azure SQL DB + Private Endpoint (provisions in ~5 min instead of 4-6h for SQL MI).
# The SSH-tunnel mechanics are identical to the SQL MI case.
#
# Usage:
#   az login
#   az account set -s <your-sub-id>
#   cd aca-ssh-repro
#   bash setup.sh
set -euo pipefail

# Git Bash / MSYS on Windows rewrites any arg that looks like a Unix path
# (e.g. /subscriptions/<id>/...) into a Windows path before passing it to az,
# which breaks ARM resource IDs. Disable that conversion globally.
export MSYS_NO_PATHCONV=1
export MSYS2_ARG_CONV_EXCL='*'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/env.sh"

echo "==> Subscription: $(az account show --query '{name:name,id:id}' -o tsv)"
echo "==> Location: ${LOC}   ResourceGroup: ${RG}"

#####################################################################
# 1. Resource group
#####################################################################
echo "==> [1/9] Resource group"
az group create -n "${RG}" -l "${LOC}" -o none

#####################################################################
# 2. VNet + subnets (ACA infra subnet + Private Endpoint subnet)
#####################################################################
echo "==> [2/9] VNet and subnets"
if ! az network vnet show -g "${RG}" -n "${VNET}" -o none 2>/dev/null; then
  az network vnet create -g "${RG}" -n "${VNET}" \
    --address-prefix "${VNET_CIDR}" \
    --subnet-name "${SNET_ACA}" --subnet-prefix "${SNET_ACA_CIDR}" -o none
fi

az network vnet subnet update -g "${RG}" --vnet-name "${VNET}" -n "${SNET_ACA}" \
  --delegations Microsoft.App/environments -o none

if ! az network vnet subnet show -g "${RG}" --vnet-name "${VNET}" -n "${SNET_PE}" -o none 2>/dev/null; then
  az network vnet subnet create -g "${RG}" --vnet-name "${VNET}" -n "${SNET_PE}" \
    --address-prefix "${SNET_PE_CIDR}" -o none
fi

#####################################################################
# 3. Azure SQL DB (server + db, Entra-only auth, public network disabled)
#    MCAPS policy requires AAD-only auth; setup.sh sets the signed-in user
#    as the Entra admin unless SQL_AAD_ADMIN_UPN/OID are provided in env.sh.
#####################################################################
echo "==> [3/9] Azure SQL server + database (Entra-only auth)"
SQL_AAD_ADMIN_UPN="${SQL_AAD_ADMIN_UPN:-$(az ad signed-in-user show --query userPrincipalName -o tsv)}"
SQL_AAD_ADMIN_OID="${SQL_AAD_ADMIN_OID:-$(az ad signed-in-user show --query id -o tsv)}"
echo "    Entra admin: ${SQL_AAD_ADMIN_UPN} (${SQL_AAD_ADMIN_OID})"

if ! az sql server show -g "${RG}" -n "${SQL_SERVER}" -o none 2>/dev/null; then
  az sql server create -g "${RG}" -n "${SQL_SERVER}" -l "${LOC}" \
    --enable-public-network false \
    --enable-ad-only-auth \
    --external-admin-principal-type User \
    --external-admin-name "${SQL_AAD_ADMIN_UPN}" \
    --external-admin-sid "${SQL_AAD_ADMIN_OID}" -o none
fi

if ! az sql db show -g "${RG}" -s "${SQL_SERVER}" -n "${SQL_DB}" -o none 2>/dev/null; then
  az sql db create -g "${RG}" -s "${SQL_SERVER}" -n "${SQL_DB}" \
    --service-objective Basic -o none
fi

SQL_HOST="${SQL_SERVER}.database.windows.net"
echo "    SQL FQDN: ${SQL_HOST}"

#####################################################################
# 4. Private Endpoint + Private DNS zone
#####################################################################
echo "==> [4/9] Private endpoint + private DNS for SQL"
SQL_SERVER_ID=$(az sql server show -g "${RG}" -n "${SQL_SERVER}" --query id -o tsv)

if ! az network private-endpoint show -g "${RG}" -n pe-sql -o none 2>/dev/null; then
  az network private-endpoint create -g "${RG}" -n pe-sql \
    --vnet-name "${VNET}" --subnet "${SNET_PE}" \
    --private-connection-resource-id "${SQL_SERVER_ID}" \
    --group-id sqlServer --connection-name pe-sql-conn -o none
fi

if ! az network private-dns zone show -g "${RG}" -n "privatelink.database.windows.net" -o none 2>/dev/null; then
  az network private-dns zone create -g "${RG}" \
    -n "privatelink.database.windows.net" -o none
fi

if ! az network private-dns link vnet show -g "${RG}" \
      --zone-name "privatelink.database.windows.net" --name link-vnet -o none 2>/dev/null; then
  az network private-dns link vnet create -g "${RG}" \
    --zone-name "privatelink.database.windows.net" \
    --name link-vnet --virtual-network "${VNET}" \
    --registration-enabled false -o none
fi

if ! az network private-endpoint dns-zone-group show -g "${RG}" \
      --endpoint-name pe-sql --name zg -o none 2>/dev/null; then
  az network private-endpoint dns-zone-group create -g "${RG}" \
    --endpoint-name pe-sql --name zg \
    --private-dns-zone "privatelink.database.windows.net" \
    --zone-name privatelink-database-windows-net -o none
fi

#####################################################################
# 5. ACR + image build
#####################################################################
echo "==> [5/9] ACR"
if ! az acr show -n "${ACR}" -o none 2>/dev/null; then
  az acr create -g "${RG}" -n "${ACR}" --sku Basic --admin-enabled false -o none
fi
ACR_LOGIN=$(az acr show -n "${ACR}" --query loginServer -o tsv)
echo "    ACR login server: ${ACR_LOGIN}"

echo "==> [5b/9] Generating SSH keys (./keys/)"
mkdir -p "${SCRIPT_DIR}/keys"
if [ ! -f "${SCRIPT_DIR}/keys/tunnel_client" ]; then
  ssh-keygen -t ed25519 -f "${SCRIPT_DIR}/keys/tunnel_client" -N "" -C "repro-client" -q
fi
if [ ! -f "${SCRIPT_DIR}/keys/ssh_host_ed25519_key" ]; then
  ssh-keygen -t ed25519 -f "${SCRIPT_DIR}/keys/ssh_host_ed25519_key" -N "" -q
fi
if [ ! -f "${SCRIPT_DIR}/keys/ssh_host_rsa_key" ]; then
  ssh-keygen -t rsa -b 4096 -f "${SCRIPT_DIR}/keys/ssh_host_rsa_key" -N "" -q
fi

echo "==> [5c/9] Building image in ACR (linux/amd64)"
# Skip rebuild if the tag already exists in the registry.
if az acr manifest list-metadata -r "${ACR}" -n "${IMAGE}" --query "[?tags[?@=='${TAG}']]" -o tsv 2>/dev/null | grep -q .; then
  echo "    ${IMAGE}:${TAG} already in registry, skipping build."
else
  # --no-logs avoids Windows CLI charmap crashes while streaming the remote build output.
  ( cd "${SCRIPT_DIR}" && az acr build -r "${ACR}" --image "${IMAGE}:${TAG}" --platform linux/amd64 --no-logs image -o none )
fi

#####################################################################
# 6. Container Apps environment (VNet-integrated, Workload Profiles)
#####################################################################
echo "==> [6/9] Container Apps environment"
SNET_ACA_ID=$(az network vnet subnet show -g "${RG}" --vnet-name "${VNET}" -n "${SNET_ACA}" --query id -o tsv)

if ! az containerapp env show -g "${RG}" -n "${CAE}" -o none 2>/dev/null; then
  az containerapp env create -g "${RG}" -n "${CAE}" -l "${LOC}" \
    --enable-workload-profiles \
    --infrastructure-subnet-resource-id "${SNET_ACA_ID}" -o none
fi

#####################################################################
# 7. Container App
#####################################################################
echo "==> [7/9] Container App"
AUTHKEY=$(cat "${SCRIPT_DIR}/keys/tunnel_client.pub")
HOSTKEY_ED=$(cat "${SCRIPT_DIR}/keys/ssh_host_ed25519_key")
HOSTKEY_RSA=$(cat "${SCRIPT_DIR}/keys/ssh_host_rsa_key")

if ! az containerapp show -g "${RG}" -n "${APP}" -o none 2>/dev/null; then
  # Customer pattern: SSH tunnel reachable from external devs over the public internet,
  # with sshd pubkey-only auth + PermitOpen as the actual authz layer.
  az containerapp create -g "${RG}" -n "${APP}" \
    --environment "${CAE}" \
    --image "${ACR_LOGIN}/${IMAGE}:${TAG}" \
    --registry-server "${ACR_LOGIN}" \
    --registry-identity system \
    --system-assigned \
    --min-replicas 1 --max-replicas 1 \
    --ingress external --transport tcp --target-port 22 --exposed-port 22 \
    --secrets "authkeys=${AUTHKEY}" "hostkeyed=${HOSTKEY_ED}" "hostkeyrsa=${HOSTKEY_RSA}" \
    --env-vars "SQLMI_HOST=${SQL_HOST}" \
    -o none
fi

# Converge ingress to the desired state on reruns (no-op if already external).
az containerapp ingress update -g "${RG}" -n "${APP}" \
  --type external --transport tcp --target-port 22 --exposed-port 22 -o none

APP_MI=$(az containerapp show -g "${RG}" -n "${APP}" --query identity.principalId -o tsv)
ACR_ID=$(az acr show -n "${ACR}" --query id -o tsv)
az role assignment create --assignee "${APP_MI}" --scope "${ACR_ID}" --role AcrPull -o none 2>/dev/null || true

#####################################################################
# 8. Patch the container app YAML to add the secret volume mounts
#    (CLI flags can't fully express secret-file volumes yet.)
#####################################################################
echo "==> [8/9] Mounting secret volumes (authkeys + hostkeys)"
TMP_YAML="${SCRIPT_DIR}/.app.current.yaml"
TMP_PATCH="${SCRIPT_DIR}/.app.patched.yaml"
az containerapp show -g "${RG}" -n "${APP}" -o yaml > "${TMP_YAML}"

# Prefer real interpreters and avoid the Windows Store 'python3' stub when running under Git-Bash on Windows.
PYBIN=""
for candidate in python3 python py; do
  if command -v "$candidate" >/dev/null 2>&1; then
    if "$candidate" -c "import yaml" >/dev/null 2>&1; then
      PYBIN="$candidate"; break
    fi
  fi
done
if [ -z "$PYBIN" ]; then
  echo "ERROR: need python with pyyaml on PATH (tried python3, python, py)." >&2
  exit 1
fi

# A native Windows Python interpreter cannot read /c/... POSIX paths; convert when running under Git-Bash.
TMP_YAML_NATIVE="${TMP_YAML}"
TMP_PATCH_NATIVE="${TMP_PATCH}"
if command -v cygpath >/dev/null 2>&1; then
  TMP_YAML_NATIVE="$(cygpath -w "${TMP_YAML}")"
  TMP_PATCH_NATIVE="$(cygpath -w "${TMP_PATCH}")"
fi

"${PYBIN}" - "${TMP_YAML_NATIVE}" "${TMP_PATCH_NATIVE}" <<'PY'
import sys, yaml
src, dst = sys.argv[1], sys.argv[2]
with open(src) as f:
    doc = yaml.safe_load(f)
tpl = doc["properties"]["template"]
# az containerapp show emits null (not []) for empty arrays; coerce so .setdefault is correct.
if tpl.get("volumes") is None:
    tpl["volumes"] = []
have = {v["name"] for v in tpl["volumes"]}
if "authkeys-vol" not in have:
    tpl["volumes"].append({
        "name": "authkeys-vol",
        "storageType": "Secret",
        "secrets": [{"secretRef": "authkeys", "path": "authorized-keys"}],
    })
if "hostkeys-vol" not in have:
    tpl["volumes"].append({
        "name": "hostkeys-vol",
        "storageType": "Secret",
        "secrets": [
            {"secretRef": "hostkeyed",  "path": "ssh_host_ed25519_key"},
            {"secretRef": "hostkeyrsa", "path": "ssh_host_rsa_key"},
        ],
    })
for c in tpl["containers"]:
    if c.get("volumeMounts") is None:
        c["volumeMounts"] = []
    names = {m["volumeName"] for m in c["volumeMounts"]}
    if "authkeys-vol" not in names:
        c["volumeMounts"].append({"volumeName": "authkeys-vol", "mountPath": "/mnt/secrets"})
    if "hostkeys-vol" not in names:
        c["volumeMounts"].append({"volumeName": "hostkeys-vol", "mountPath": "/mnt/hostkeys"})
    if c.get("probes") is None:
        c["probes"] = []
    if not any(p.get("type") == "Liveness" for p in c["probes"]):
        c["probes"].append({
            "type": "Liveness",
            "tcpSocket": {"port": 22},
            "periodSeconds": 30,
        })
with open(dst, "w") as f:
    yaml.safe_dump(doc, f, sort_keys=False)
PY

az containerapp update -g "${RG}" -n "${APP}" --yaml "${TMP_PATCH_NATIVE}" -o none
rm -f "${TMP_YAML}" "${TMP_PATCH}"

#####################################################################
# 9. Summary
#####################################################################
echo "==> [9/9] Done."
APP_FQDN=$(az containerapp show -g "${RG}" -n "${APP}" --query properties.configuration.ingress.fqdn -o tsv)
cat <<EOF

-------------------------------------------------------------------
Resources:
  RG          : ${RG}
  VNet        : ${VNET}   (ACA subnet ${SNET_ACA_CIDR}, PE subnet ${SNET_PE_CIDR})
  ACR         : ${ACR_LOGIN}
  CAE         : ${CAE}
  App         : ${APP}    (external TCP ingress, port 22 -- public)
  App FQDN    : ${APP_FQDN}    (resolvable from the public internet)

  SQL server  : ${SQL_HOST}    (public network disabled; reachable via Private Endpoint)
  SQL admin   : ${SQL_AAD_ADMIN_UPN}   (Entra-only auth)
  SQL db      : ${SQL_DB}

Tail logs:
  az containerapp logs show -n ${APP} -g ${RG} --type console --follow

To SSH-tunnel into the DB from ANY external dev laptop (no VPN):
  ssh -i keys/tunnel_client -N -L 11433:${SQL_HOST}:1433 tunneluser@${APP_FQDN}

Then query using your Entra credentials (no SQL password). Azure SQL routes by
TLS SNI, so connect using the REAL FQDN (not 127.0.0.1). Either:
  (a) Linux/macOS/WSL: add a hosts entry so the FQDN resolves to 127.0.0.1:
      echo "127.0.0.1 ${SQL_HOST}" | sudo tee -a /etc/hosts
      TOKEN=\$(az account get-access-token --resource https://database.windows.net/ --query accessToken -o tsv)
      sqlcmd -S "${SQL_HOST},11433" -d ${SQL_DB} -G --access-token "\$TOKEN" \\
        -Q "SELECT SUSER_SNAME(), DB_NAME(), @@VERSION"

  (b) Windows PowerShell: see README.md "Test the tunnel" for the elevated
      hosts-file edit + Invoke-Sqlcmd -AccessToken snippet.
-------------------------------------------------------------------
EOF
