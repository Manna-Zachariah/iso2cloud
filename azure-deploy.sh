#!/usr/bin/env bash
# iso2cloud - Phase 7: fixed VHD -> Azure managed disk -> managed image -> running Azure VM
#
# Needs: Azure for Students subscription. The script signs you in with a code
# (open the link it shows on your Mac and type the code).
# Region: northcentralus by default. Override if your subscription does not allow it:
#   AZURE_LOCATION=eastus bash azure-deploy.sh
set -euo pipefail
export PATH="$HOME/iso2cloud/bin:$PATH"

LOC="${AZURE_LOCATION:-northcentralus}"
SIZE="${AZURE_VM_SIZE:-Standard_B2ats_v2}"
RG=iso2cloud-rg
DISK=iso2cloud-disk
IMAGE=iso2cloud-image
VM=iso2cloud-demo
NSG=iso2cloud-nsg
B="$HOME/iso2cloud/build"
VHD="$B/iso2cloud.vhd"
KEY="$HOME/.ssh/iso2cloud_cloud"
AZVENV="$HOME/iso2cloud/azvenv"
trap 'st stage azure failed "Stopped - see terminal output" || true' ERR

[ -f "$VHD" ] || { echo "iso2cloud.vhd not found - run convert-image.sh first"; exit 1; }
[ -f "$KEY" ] || ssh-keygen -q -t ed25519 -N '' -f "$KEY" -C iso2cloud-cloud

echo "==> 1/8 Tools (Azure CLI, AzCopy) - the first run takes a few minutes"
if ! command -v az > /dev/null; then
  [ -x "$AZVENV/bin/az" ] || { python3 -m venv "$AZVENV" && "$AZVENV/bin/pip" install -q azure-cli; }
  ln -sf "$AZVENV/bin/az" "$HOME/iso2cloud/bin/az"
fi
if ! command -v azcopy > /dev/null; then
  rm -rf /tmp/azcopy && mkdir -p /tmp/azcopy
  curl -sSL https://aka.ms/downloadazcopy-v10-linux | tar -xz -C /tmp/azcopy --strip-components=1
  cp /tmp/azcopy/azcopy "$HOME/iso2cloud/bin/azcopy"
fi
az config set core.only_show_errors=true > /dev/null 2>&1 || true

echo "==> 2/8 Signing in to Azure"
[ "${AZURE_RELOGIN:-0}" = "1" ] && az logout > /dev/null 2>&1 || true
if ! az account show > /dev/null 2>&1; then
  echo "   On your Mac, open the link below and enter the code it shows."
  az login --use-device-code > /dev/null
fi
# Pick the subscription: AZURE_SUBSCRIPTION if given, else "Azure for Students",
# else the only enabled subscription on this account (e.g. a personal free account)
if [ -n "${AZURE_SUBSCRIPTION:-}" ]; then
  az account set --subscription "$AZURE_SUBSCRIPTION"
else
  PICK=$(az account list --query "[?name=='Azure for Students' && state=='Enabled'].id | [0]" -o tsv)
  if [ -z "$PICK" ]; then
    COUNT=$(az account list --query "length([?state=='Enabled'])" -o tsv)
    [ "$COUNT" = "1" ] && PICK=$(az account list --query "[?state=='Enabled'].id | [0]" -o tsv)
  fi
  if [ -z "$PICK" ]; then
    echo "   More than one subscription - choose one. Your subscriptions:"
    az account list --query "[].{Name:name, Id:id, State:state}" -o table
    echo "   Rerun with: AZURE_SUBSCRIPTION=<Id> bash ~/iso2cloud/azure-deploy.sh"
    exit 1
  fi
  az account set --subscription "$PICK"
fi
SUB=$(az account show --query name -o tsv)
echo "   Subscription: $SUB"
# Tags. Owner + Project always. Northeastern's university subscriptions also require
# "Cost Center" and "IaC managed": set AZURE_COST_CENTER for those (not needed on a personal account).
OWNER=$(az account show --query user.name -o tsv)
TAGS=("Owner=$OWNER" "Project=iso2cloud")
# (Tag names with spaces are only added when needed: some az commands reject them)
[ -n "${AZURE_COST_CENTER:-}" ] && TAGS+=("Cost Center=$AZURE_COST_CENTER" "IaC managed=${AZURE_IAC_TAG:-iso2cloud}")
echo "   Tags: ${TAGS[*]}"
st stage azure running "Creating managed disk and uploading VHD (AzCopy)"
st result "Azure region" "$LOC"

echo "==> 3/8 Resource group $RG in $LOC"
az provider register -n Microsoft.Compute --wait > /dev/null 2>&1 || true
az provider register -n Microsoft.Network --wait > /dev/null 2>&1 || true
az group create -n "$RG" -l "$LOC" --tags "${TAGS[@]}" -o none

echo "==> 4/8 Empty managed disk, sized exactly to the VHD"
VHD_BYTES=$(stat -c %s "$VHD")
az disk delete -g "$RG" -n "$DISK" --yes -o none 2> /dev/null || true
az disk create -g "$RG" -n "$DISK" -l "$LOC" --os-type Linux --hyper-v-generation V2 \
  --upload-type Upload --upload-size-bytes "$VHD_BYTES" --sku Standard_LRS --tags "${TAGS[@]}" -o none

echo "==> 5/8 Uploading the VHD straight into the disk (AzCopy, several minutes)"
SAS=$(az disk grant-access -g "$RG" -n "$DISK" --access-level Write --duration-in-seconds 86400 --query accessSAS -o tsv)
azcopy copy "$VHD" "$SAS" --blob-type PageBlob --log-level ERROR
az disk revoke-access -g "$RG" -n "$DISK" -o none
DISK_ID=$(az disk show -g "$RG" -n "$DISK" --query id -o tsv)

echo "==> 6/8 Creating the managed image (Generation 2 / UEFI)"
az image delete -g "$RG" -n "$IMAGE" -o none 2> /dev/null || true
IMAGE_ID=$(az image create -g "$RG" -n "$IMAGE" -l "$LOC" --source "$DISK_ID" \
  --os-type Linux --hyper-v-generation V2 --tags "${TAGS[@]}" --query id -o tsv)
st result "Azure image" "$IMAGE · Gen2 · from managed disk $DISK"
st stage azure running "Image $IMAGE created - launching VM"

echo "==> 7/8 Network security group (SSH from this build host only, HTTP from anywhere)"
MYIP=$(curl -s https://checkip.amazonaws.com)
az network nsg create -g "$RG" -n "$NSG" -l "$LOC" --tags "${TAGS[@]}" -o none
az network nsg rule create -g "$RG" --nsg-name "$NSG" -n allow-ssh-build-host --priority 1000 \
  --protocol Tcp --destination-port-ranges 22 --source-address-prefixes "$MYIP/32" --access Allow -o none
az network nsg rule create -g "$RG" --nsg-name "$NSG" -n allow-http --priority 1010 \
  --protocol Tcp --destination-port-ranges 80 --source-address-prefixes '*' --access Allow -o none

echo "==> 8/8 Launching the VM ($SIZE) from the custom image (a few minutes)"
az vm delete -g "$RG" -n "$VM" --yes -o none 2> /dev/null || true
az vm create -g "$RG" -n "$VM" -l "$LOC" --image "$IMAGE_ID" --size "$SIZE" \
  --security-type Standard --admin-username ubuntu --ssh-key-values "$KEY.pub" \
  --nsg "$NSG" --public-ip-sku Standard --os-disk-delete-option Delete --enable-agent false --tags "${TAGS[@]}" -o none
az vm boot-diagnostics enable -g "$RG" -n "$VM" -o none 2> /dev/null || true
IP=$(az vm show -d -g "$RG" -n "$VM" --query publicIps -o tsv)
echo "   VM $VM at $IP"

cat > "$B/azure.env" << EOF
AZURE_LOCATION=$LOC
RESOURCE_GROUP=$RG
DISK=$DISK
IMAGE_ID=$IMAGE_ID
VM=$VM
VM_SIZE=$SIZE
PUBLIC_IP=$IP
EOF

echo -n "==> Waiting for the test page (up to 6 min) "
OK=0
for i in $(seq 1 72); do
  if curl -s --max-time 4 "http://$IP/" | grep -q "Booted from my custom image"; then OK=1; break; fi
  echo -n "."; sleep 5
done
echo
if [ "$OK" -eq 1 ]; then
  CLOUD=$(ssh -i "$KEY" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 "ubuntu@$IP" 'cloud-init query v1.cloud_name' 2> /dev/null || echo "?")
  echo "   Test page is up. SSH works. cloud-init says this cloud is: $CLOUD"
  st result "Azure VM" "$VM · $SIZE · $IP"
  st link azure "http://$IP/"
  st stage azure done "Image $IMAGE → VM $VM booted, SSH + test page verified"
  echo
  echo "Done! Open http://$IP/ in your browser."
  echo "SSH from this VM:  ssh -i $KEY ubuntu@$IP"
else
  st stage azure failed "VM $VM launched but test page did not respond"
  echo "The VM launched but the test page did not answer. Boot log (last 40 lines):"
  az vm boot-diagnostics get-boot-log -g "$RG" -n "$VM" 2> /dev/null | tail -n 40 || true
  exit 1
fi
