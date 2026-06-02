# Tunable variables for the repro environment.
# Source this from setup.sh / teardown.sh, or `set -a; . env.sh; set +a` it.

LOC="centralus"
RG="rg-acassh-repro"

VNET="vnet-repro"
VNET_CIDR="10.60.0.0/16"
SNET_ACA="snet-aca"
SNET_ACA_CIDR="10.60.0.0/23"       # ACA Workload Profiles needs /27+, /23 is safe headroom
SNET_PE="snet-pe"
SNET_PE_CIDR="10.60.2.0/27"        # subnet for the SQL DB private endpoint

CAE="cae-repro"

ACR="acrreproacassh17142"      # globally unique; lowercase, no hyphens.
IMAGE="ssh-tunnel"
# v3 = Dockerfile fix for the locked-account 'Permission denied (publickey)' issue
# (useradd -m leaves the password field as '!' which sshd treats as locked).
TAG="v3"

APP="aca-ssh-repro"

# Azure SQL DB (logical server + db, public network disabled, reached via Private Endpoint)
# MCAPS policy 'AzureSQL_WithoutAzureADOnlyAuthentication_Deny' requires Entra-only auth,
# so the SQL admin is an Entra principal (the user running setup.sh) and there is no SQL password.
SQL_SERVER="sqlrepro17142"     # globally unique
SQL_DB="appdb"
# Entra admin is auto-detected from `az ad signed-in-user show` in setup.sh; override here if needed.
# SQL_AAD_ADMIN_UPN="someone@contoso.com"
# SQL_AAD_ADMIN_OID="<objectId>"
