#!/usr/bin/env bash
# iso2cloud - Phase 6: RAW disk -> EBS snapshot -> AMI -> running EC2 server
#
# Needs: AWS Learner Lab running, and its credentials in ~/.aws/credentials
# Region: us-east-1 by default. Override with:  AWS_REGION=us-west-2 bash aws-deploy.sh
set -euo pipefail
export PATH="$HOME/iso2cloud/bin:$PATH"
export AWS_DEFAULT_REGION="${AWS_REGION:-us-east-1}"
export AWS_PAGER=""

B="$HOME/iso2cloud/build"
RAW="$B/iso2cloud.raw"
KEY="$HOME/.ssh/iso2cloud_cloud"
VENV="$HOME/iso2cloud/venv"
INSTANCE_TYPE=t3.micro
trap 'st stage aws failed "Stopped - see terminal output" || true' ERR

[ -f "$RAW" ] || { echo "iso2cloud.raw not found - run convert-image.sh first"; exit 1; }
[ -s "$HOME/.aws/credentials" ] || { echo "No AWS credentials. Paste Learner Lab's 'AWS CLI' block into ~/.aws/credentials first."; exit 1; }

echo "==> 1/8 Tools (AWS CLI, boto3)"
if ! command -v aws > /dev/null; then
  curl -sSLo /tmp/awscliv2.zip https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip
  rm -rf /tmp/aws && unzip -q -o /tmp/awscliv2.zip -d /tmp
  sudo /tmp/aws/install --update
fi
[ -x "$VENV/bin/python" ] || python3 -m venv "$VENV"
"$VENV/bin/pip" install -q --upgrade boto3

echo "==> 2/8 Checking the Learner Lab credentials"
aws sts get-caller-identity --query Arn --output text || { echo "Credentials rejected - restart the lab and paste fresh ones"; exit 1; }
st stage aws running "Uploading disk to an EBS snapshot (EBS Direct API)"
st result "AWS region" "$AWS_DEFAULT_REGION"

echo "==> 3/8 Uploading the RAW disk straight into an EBS snapshot (several minutes)"
SNAP=$("$VENV/bin/python" "$HOME/iso2cloud/ebs_upload.py" "$RAW" "iso2cloud: Ubuntu 24.04.5 root disk built on NEU Pextra")
echo "   Snapshot: $SNAP - waiting for EBS to finish processing it"
aws ec2 wait snapshot-completed --snapshot-ids "$SNAP"

echo "==> 4/8 Registering the AMI (UEFI, ENA networking)"
NAME="iso2cloud-ubuntu-24.04.5-$(date -u +%Y%m%d-%H%M)"
AMI=$(aws ec2 register-image \
  --name "$NAME" \
  --description "Built from ubuntu-24.04.5-live-server-amd64.iso by iso2cloud on the NEU Pextra private cloud" \
  --architecture x86_64 --virtualization-type hvm --ena-support --boot-mode uefi \
  --root-device-name /dev/sda1 \
  --block-device-mappings "DeviceName=/dev/sda1,Ebs={SnapshotId=$SNAP,VolumeType=gp3,DeleteOnTermination=true}" \
  --query ImageId --output text)
aws ec2 wait image-available --image-ids "$AMI"
echo "   AMI: $AMI ($NAME)"
st result "AMI ID" "$AMI"
st stage aws running "AMI $AMI registered - launching EC2"

echo "==> 5/8 Network access: security group (SSH from this build host only, HTTP from anywhere)"
VPC=$(aws ec2 describe-vpcs --filters Name=isDefault,Values=true --query 'Vpcs[0].VpcId' --output text)
SG=$(aws ec2 describe-security-groups --filters Name=group-name,Values=iso2cloud-sg Name=vpc-id,Values="$VPC" --query 'SecurityGroups[0].GroupId' --output text)
if [ "$SG" = "None" ]; then
  SG=$(aws ec2 create-security-group --group-name iso2cloud-sg --vpc-id "$VPC" \
       --description "iso2cloud demo: SSH from build host, HTTP from anywhere" --query GroupId --output text)
fi
MYIP=$(curl -s https://checkip.amazonaws.com)
aws ec2 authorize-security-group-ingress --group-id "$SG" --protocol tcp --port 22 --cidr "$MYIP/32" > /dev/null 2>&1 || true
aws ec2 authorize-security-group-ingress --group-id "$SG" --protocol tcp --port 80 --cidr 0.0.0.0/0 > /dev/null 2>&1 || true
echo "   Security group $SG (SSH allowed from $MYIP)"

echo "==> 6/8 SSH key pair"
[ -f "$KEY" ] || ssh-keygen -q -t ed25519 -N '' -f "$KEY" -C iso2cloud-cloud
if ! aws ec2 describe-key-pairs --key-names iso2cloud > /dev/null 2>&1; then
  aws ec2 import-key-pair --key-name iso2cloud --public-key-material "fileb://$KEY.pub" > /dev/null
fi

echo "==> 7/8 Launching EC2 ($INSTANCE_TYPE) from the custom AMI"
IID=$(aws ec2 run-instances --image-id "$AMI" --instance-type "$INSTANCE_TYPE" \
  --key-name iso2cloud --security-group-ids "$SG" \
  --tag-specifications 'ResourceType=instance,Tags=[{Key=Name,Value=iso2cloud-demo}]' \
  --query 'Instances[0].InstanceId' --output text)
aws ec2 wait instance-running --instance-ids "$IID"
# Elastic IP keeps the same address if the lab stops and restarts the server (falls back if not allowed)
if ALLOC=$(aws ec2 allocate-address --domain vpc --query AllocationId --output text 2> /dev/null); then
  aws ec2 associate-address --instance-id "$IID" --allocation-id "$ALLOC" > /dev/null || true
fi
IP=$(aws ec2 describe-instances --instance-ids "$IID" --query 'Reservations[0].Instances[0].PublicIpAddress' --output text)
echo "   Instance $IID at $IP"

cat > "$B/aws.env" << EOF
AWS_REGION=$AWS_DEFAULT_REGION
SNAPSHOT_ID=$SNAP
AMI_ID=$AMI
AMI_NAME=$NAME
SECURITY_GROUP=$SG
INSTANCE_ID=$IID
PUBLIC_IP=$IP
EOF

echo -n "==> 8/8 Waiting for the server to boot and serve the test page (up to 6 min) "
OK=0
for i in $(seq 1 72); do
  if curl -s --max-time 4 "http://$IP/" | grep -q "Booted from my custom image"; then OK=1; break; fi
  echo -n "."; sleep 5
done
echo
if [ "$OK" -eq 1 ]; then
  CLOUD=$(ssh -i "$KEY" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 "ubuntu@$IP" 'cloud-init query v1.cloud_name' 2> /dev/null || echo "?")
  echo "   Test page is up. SSH works. cloud-init says this cloud is: $CLOUD"
  st result "EC2 instance" "$IID · $INSTANCE_TYPE · $IP"
  st link aws "http://$IP/"
  st stage aws done "AMI $AMI → EC2 $IID booted, SSH + test page verified"
  echo
  echo "Done! Open http://$IP/ in your browser."
  echo "SSH from this VM:  ssh -i $KEY ubuntu@$IP"
else
  st stage aws failed "EC2 $IID launched but test page did not respond"
  echo "The server launched but the test page did not answer. Boot log (last 40 lines):"
  aws ec2 get-console-output --instance-id "$IID" --latest --output text | tail -n 40 || true
  exit 1
fi
