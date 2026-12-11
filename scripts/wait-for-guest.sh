#!/usr/bin/env bash
# Poll the test host (via SSM) until the lab guest VM is up, or time out.
# The host userdata (hyperforge-core/modules/hypervisor-host/templates) drops
# one of two sentinel files:
#   started  -> guest is running:   /var/run/hyperforge-guest-started | C:\hyperforge\guest-started
#   failed   -> a step failed:      /var/run/hyperforge-guest-failed  | C:\hyperforge\guest-failed
# A failed sentinel ends the wait immediately with the host's error, instead of
# burning the whole timeout on a host that will never come up.
set -euo pipefail

LEG="${1:?leg}"
RUN_ID="${2:?run id}"
TIMEOUT_SECS="${3:-1200}"

INSTANCE_ID=$(aws ec2 describe-instances \
  --filters "Name=tag:run-id,Values=$RUN_ID" "Name=instance-state-name,Values=running" \
  --query 'Reservations[0].Instances[0].InstanceId' --output text)

if [[ "$INSTANCE_ID" == "None" ]]; then
  echo "error: no running instance for run-id=$RUN_ID" >&2
  exit 1
fi

# Exit codes of the probe: 0 started, 1 not yet, 2 failed (stdout = reason).
if [[ "$LEG" == "hyperv" ]]; then
  DOC="AWS-RunPowerShellScript"
  CHECK='if (Test-Path C:\hyperforge\guest-failed) { Get-Content C:\hyperforge\guest-failed; exit 2 }; if (Test-Path C:\hyperforge\guest-started) { exit 0 }; exit 1'
else
  DOC="AWS-RunShellScript"
  CHECK='if [ -f /var/run/hyperforge-guest-failed ]; then cat /var/run/hyperforge-guest-failed; exit 2; fi; test -f /var/run/hyperforge-guest-started'
fi
PARAMS=$(jq -cn --arg c "$CHECK" '{commands: [$c]}')

DEADLINE=$(( $(date +%s) + TIMEOUT_SECS ))
while (( $(date +%s) < DEADLINE )); do
  CMD_ID=$(aws ssm send-command \
    --instance-ids "$INSTANCE_ID" \
    --document-name "$DOC" \
    --parameters "$PARAMS" \
    --query 'Command.CommandId' --output text 2>/dev/null) || { sleep 15; continue; }

  sleep 10
  read -r STATUS CODE < <(aws ssm get-command-invocation \
    --command-id "$CMD_ID" --instance-id "$INSTANCE_ID" \
    --query '[Status,ResponseCode]' --output text 2>/dev/null || echo "Pending -1")

  case "$STATUS" in
    Success)
      echo "guest is up on $INSTANCE_ID ($LEG)"
      exit 0
      ;;
    Failed)
      if [[ "$CODE" == "2" ]]; then
        echo "error: guest start failed on $INSTANCE_ID ($LEG):" >&2
        aws ssm get-command-invocation \
          --command-id "$CMD_ID" --instance-id "$INSTANCE_ID" \
          --query 'StandardOutputContent' --output text >&2 || true
        exit 1
      fi
      ;;
  esac
  echo "waiting for guest on $INSTANCE_ID ($LEG): last check $STATUS"
  sleep 20
done

echo "error: guest did not come up within ${TIMEOUT_SECS}s" >&2
exit 1
