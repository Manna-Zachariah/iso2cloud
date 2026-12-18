#!/usr/bin/env bash
# iso2cloud - remove the AWS resources from the last aws-deploy.sh run
# (EC2 server, its Elastic IP, the AMI and its snapshot).
# Keeps the security group and key pair, which the next deploy reuses.
set -uo pipefail
export AWS_PAGER=""
ENV="$HOME/iso2cloud/build/aws.env"
[ -f "$ENV" ] || { echo "Nothing to clean up ($ENV not found)"; exit 0; }
# shellcheck disable=SC1090
source "$ENV"
export AWS_DEFAULT_REGION="$AWS_REGION"

echo "This will delete from $AWS_REGION:"
echo "  EC2 server  $INSTANCE_ID"
echo "  AMI         $AMI_ID"
echo "  Snapshot    $SNAPSHOT_ID"
read -r -p "Type yes to continue: " ANSWER
[ "$ANSWER" = "yes" ] || { echo "Cancelled."; exit 1; }

ALLOC=$(aws ec2 describe-addresses --filters Name=instance-id,Values="$INSTANCE_ID" --query 'Addresses[0].AllocationId' --output text 2> /dev/null)

echo "==> Terminating $INSTANCE_ID"
aws ec2 terminate-instances --instance-ids "$INSTANCE_ID" > /dev/null
aws ec2 wait instance-terminated --instance-ids "$INSTANCE_ID"

if [ -n "$ALLOC" ] && [ "$ALLOC" != "None" ]; then
  echo "==> Releasing Elastic IP $ALLOC"
  aws ec2 release-address --allocation-id "$ALLOC"
fi

echo "==> Deregistering $AMI_ID and deleting $SNAPSHOT_ID"
aws ec2 deregister-image --image-id "$AMI_ID"
aws ec2 delete-snapshot --snapshot-id "$SNAPSHOT_ID"

mv "$ENV" "$ENV.deleted-$(date +%s)"
echo "Done."
