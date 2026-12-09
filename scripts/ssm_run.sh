#!/bin/bash
# Usage: ssm_run.sh <instance-id> <local-script> [timeout-seconds]   -> runs script as root via SSM, prints output
set -euo pipefail; source "$(dirname "$0")/env.sh"
IID=$1; SCRIPT=$2; TO=${3:-600}
B64=$(base64 -w0 "$SCRIPT")
CMD=$(aws ssm send-command --instance-ids "$IID" --document-name AWS-RunShellScript --timeout-seconds 3600 \
  --parameters "{\"commands\":[\"echo $B64 | base64 -d > /tmp/run.sh && bash /tmp/run.sh\"],\"executionTimeout\":[\"$TO\"]}" \
  --query Command.CommandId --output text)
while :; do
  S=$(aws ssm get-command-invocation --command-id $CMD --instance-id $IID --query Status --output text 2>/dev/null || echo Pending)
  case $S in Pending|InProgress|Delayed) sleep 5;; *) break;; esac
done
aws ssm get-command-invocation --command-id $CMD --instance-id $IID --query '[StandardOutputContent,StandardErrorContent]' --output text
echo "== status: $S"; [ "$S" = Success ]
