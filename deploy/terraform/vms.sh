#!/usr/bin/env bash
# vms.sh stop|start|sweep
#   stop   stop the AWS instances
#   start  the next session: VMs converge to the current release at boot
#   sweep  after make down: fail if anything billable is left outside the persistent stack
set -euo pipefail
regions=(ap-south-1 ap-south-2)

instances() { # instances <region> <states>
  aws ec2 describe-instances --region "$1" --filters Name=tag:stack,Values=session "Name=instance-state-name,Values=$2" \
    --query 'Reservations[].Instances[].InstanceId' --output text
}

case ${1:-} in
stop)
  for r in "${regions[@]}"; do
    ids=$(instances "$r" pending,running)
    [ -z "$ids" ] || aws ec2 stop-instances --region "$r" --instance-ids $ids --output text >/dev/null
  done
  echo stopped
  ;;
start)
  for r in "${regions[@]}"; do
    ids=$(instances "$r" stopped,stopping)
    [ -z "$ids" ] || aws ec2 start-instances --region "$r" --instance-ids $ids --output text >/dev/null
  done
  echo started
  ;;
sweep)
  left=0
  # report <what> <command...>: a query that fails proves nothing, so it fails the sweep.
  report() {
    local out
    out=$("${@:2}") || { echo "sweep: query failed: $1" >&2; exit 2; }
    [ -z "$out" ] || { echo "LEFT: $1: $(echo $out)"; left=1; }
  }
  for r in "${regions[@]}"; do
    report "$r instances" instances "$r" pending,running,stopping,stopped
    report "$r elastic IPs" aws ec2 describe-addresses --region "$r" --query 'Addresses[].PublicIp' --output text
    report "$r unattached volumes" aws ec2 describe-volumes --region "$r" --filters Name=status,Values=available --query 'Volumes[].VolumeId' --output text
    report "$r snapshots" aws ec2 describe-snapshots --region "$r" --owner-ids self --query 'Snapshots[].SnapshotId' --output text
    report "$r VPCs" aws ec2 describe-vpcs --region "$r" --filters Name=tag:stack,Values=session --query 'Vpcs[].VpcId' --output text
  done
  [ $left = 0 ] && echo "sweep: nothing left"
  exit $left
  ;;
*)
  echo "usage: $0 stop|start|sweep" >&2
  exit 2
  ;;
esac
