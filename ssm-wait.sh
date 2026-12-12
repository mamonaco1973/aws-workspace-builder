#!/bin/bash

# Get activation_id from Secrets Manager
ACTIVATION_ID=$(aws secretsmanager get-secret-value \
  --secret-id hybrid_activation \
  --region us-east-1 \
  --query SecretString \
  --output text | jq -r '.activation_id' | xargs)

# If activation_id is empty, bail
if [[ -z "$ACTIVATION_ID" ]]; then
  echo "ERROR: activation_id is empty from Secrets Manager"
  exit 1
fi

echo "NOTE: Looking for ActivationId: $ACTIVATION_ID"

# Poll for MI_ID tied to this activation and Online
MAX_ATTEMPTS=120   # 1 hour with 30s interval
INTERVAL=30
COUNT=0
MI_ID=""

while [[ -z "$MI_ID" ]]; do
  MI_ID=$(aws ssm describe-instance-information \
    --region us-east-1 \
    --query "InstanceInformationList[?ActivationId=='${ACTIVATION_ID}' && PingStatus=='Online'].InstanceId" \
    --output text | xargs)

  if [[ -n "$MI_ID" ]]; then
    echo "NOTE: Managed Instance is Online: $MI_ID"
    break
  fi

  if (( COUNT >= MAX_ATTEMPTS )); then
    echo "ERROR: Timed out waiting for managed instance with ActivationId=$ACTIVATION_ID to come Online"
    exit 1
  fi

  echo "WARNING: Waiting for Managed Instance to register + come Online... attempt $((COUNT+1))/$MAX_ATTEMPTS"
  sleep $INTERVAL
  COUNT=$((COUNT+1))
done


# ------------------------------------------------------------------------------
# Wait for the WorkSpace to settle
# ------------------------------------------------------------------------------
# A new WorkSpace restarts itself a few times after provisioning ("Installing
# pending updates"), and SSM often comes Online between two of those restarts.
# An install sent then gets cut off. Wait until Windows has been up for 10
# minutes with no reboot pending; if a pending reboot lingers, do it ourselves.

SETTLE_PS='$up = [int]((Get-Date) - (Get-CimInstance Win32_OperatingSystem).LastBootUpTime).TotalMinutes
$cbs = Test-Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending"
$wu  = Test-Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired"
Write-Output "$up $($cbs -or $wu)"'

settle_check() {
  local cid status
  cid=$(aws ssm send-command \
    --region us-east-1 \
    --instance-ids "$MI_ID" \
    --document-name AWS-RunPowerShellScript \
    --parameters "$(jq -n --arg c "$SETTLE_PS" '{commands:[$c]}')" \
    --timeout-seconds 120 \
    --query Command.CommandId --output text 2>/dev/null) || return 1
  for _ in $(seq 1 24); do
    sleep 5
    status=$(aws ssm get-command-invocation --region us-east-1 \
      --command-id "$cid" --instance-id "$MI_ID" \
      --query Status --output text 2>/dev/null)
    case "$status" in
      Success)
        aws ssm get-command-invocation --region us-east-1 \
          --command-id "$cid" --instance-id "$MI_ID" \
          --query StandardOutputContent --output text | tr -d '\r' | head -1
        return 0 ;;
      Pending|InProgress|Delayed|"") ;;
      *) return 1 ;;
    esac
  done
  return 1
}

# The builder WorkSpace, found by its Name tag (as in build_bundle.sh)
WORKSPACE_ID=""
for wsid in $(aws workspaces describe-workspaces --region us-east-1 \
                --query "Workspaces[].WorkspaceId" --output text); do
  if aws workspaces describe-tags --region us-east-1 --resource-id "$wsid" \
       --query "TagList[?Key=='Name'].Value" --output text \
       | grep -q "WBuilder WorkSpace"; then
    WORKSPACE_ID="$wsid"
    break
  fi
done

SETTLE_MINUTES=10
REBOOTED=false
for attempt in $(seq 1 45); do
  result=$(settle_check) || result=""
  read -r UPTIME PENDING <<< "$result"

  if [[ -z "$UPTIME" ]]; then
    echo "WARNING: WorkSpace not answering (restarting?), waiting... attempt $attempt/45"
  elif [[ "$PENDING" == "True" && "$UPTIME" -ge 15 && "$REBOOTED" == false ]]; then
    echo "NOTE: Reboot still pending after ${UPTIME} min of uptime; rebooting WorkSpace $WORKSPACE_ID"
    aws workspaces reboot-workspaces --region us-east-1 \
      --reboot-workspace-requests "[{\"WorkspaceId\":\"$WORKSPACE_ID\"}]" >/dev/null
    REBOOTED=true
  elif [[ "$PENDING" == "False" && "$UPTIME" -ge "$SETTLE_MINUTES" ]]; then
    echo "NOTE: WorkSpace settled (up ${UPTIME} min, no reboot pending)"
    exit 0
  else
    echo "NOTE: Waiting for WorkSpace to settle (up ${UPTIME} min, reboot pending: ${PENDING})"
  fi
  sleep 60
done

echo "ERROR: WorkSpace did not settle within 45 minutes"
exit 1
