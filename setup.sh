#!/usr/bin/env bash
# Full deployment for the PANW stock agent. Run section by section (not
# blindly end-to-end) - some steps require you to note down an ARN and
# paste it into the next command. See README.md for the full walkthrough.
set -euo pipefail

REGION="us-east-1"                     # match your Bedrock model access region
EMAIL="you@example.com"
TICKER="PANW"
AGENT_NAME="panw_stock_agent"
TABLE_NAME="stock-agent-alert-state"
TOPIC_NAME="stock-agent-notifications"
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)

echo "Account: $ACCOUNT_ID  Region: $REGION"

# ============================================================
# 1. SNS topic + email subscription
# ============================================================
TOPIC_ARN=$(aws sns create-topic --name "$TOPIC_NAME" --region "$REGION" \
  --query 'TopicArn' --output text)
aws sns subscribe --topic-arn "$TOPIC_ARN" --protocol email \
  --notification-endpoint "$EMAIL" --region "$REGION"
echo "SNS topic: $TOPIC_ARN"
echo "-> Check $EMAIL and click Confirm subscription before alerts will arrive."

# ============================================================
# 2. DynamoDB dedupe table (TTL enabled)
# ============================================================
aws dynamodb create-table \
  --table-name "$TABLE_NAME" \
  --attribute-definitions AttributeName=alert_key,AttributeType=S \
  --key-schema AttributeName=alert_key,KeyType=HASH \
  --billing-mode PAY_PER_REQUEST \
  --region "$REGION"
aws dynamodb wait table-exists --table-name "$TABLE_NAME" --region "$REGION"
aws dynamodb update-time-to-live \
  --table-name "$TABLE_NAME" \
  --time-to-live-specification "Enabled=true, AttributeName=ttl" \
  --region "$REGION"
echo "DynamoDB table: $TABLE_NAME"

# ============================================================
# 3. Agent execution role (what the agent assumes at runtime)
# ============================================================
sed -e "s/ACCOUNT_ID/${ACCOUNT_ID}/g" -e "s/REGION/${REGION}/g" \
  infra/execution-trust-policy.json > /tmp/exec-trust.json
sed -e "s/ACCOUNT_ID/${ACCOUNT_ID}/g" -e "s/REGION/${REGION}/g" \
  infra/execution-permissions-policy.json > /tmp/exec-perms.json

EXEC_ROLE_ARN=$(aws iam create-role \
  --role-name AgentCoreExecutionRole-panw-stock-agent \
  --assume-role-policy-document file:///tmp/exec-trust.json \
  --query 'Role.Arn' --output text)

aws iam put-role-policy \
  --role-name AgentCoreExecutionRole-panw-stock-agent \
  --policy-name panw-stock-agent-permissions \
  --policy-document file:///tmp/exec-perms.json

echo "Execution role: $EXEC_ROLE_ARN"
echo "-> Wait ~10s for IAM to propagate before deploying."
sleep 10

# ============================================================
# 4. Configure + deploy the agent (starter toolkit)
#    Run these two from the app/ directory, not infra/.
# ============================================================
echo ""
echo "Now run, from the app/ directory:"
echo ""
echo "  agentcore configure --entrypoint agent.py --name ${AGENT_NAME} \\"
echo "    --execution-role ${EXEC_ROLE_ARN} --region ${REGION}"
echo ""
echo "  agentcore launch --env SNS_TOPIC_ARN=${TOPIC_ARN} \\"
echo "    --env ALERT_STATE_TABLE=${TABLE_NAME}"
echo ""
echo "After launch completes, run 'agentcore status' and copy the Agent"
echo "Runtime ARN - you'll need it for the scheduler step below."
echo ""
echo "Test it with:"
echo '  agentcore invoke '"'"'{"mode":"daily_summary","ticker":"'"${TICKER}"'"}'"'"
echo ""
read -p "Press Enter once you've deployed and have the Agent Runtime ARN ready..."
read -p "Paste the Agent Runtime ARN: " AGENT_RUNTIME_ARN

# ============================================================
# 5. Scheduler role (what EventBridge Scheduler assumes to call the agent)
# ============================================================
python3 - "$ACCOUNT_ID" "$REGION" <<'PYEOF'
import json, sys
account_id, region = sys.argv[1], sys.argv[2]
with open("infra/scheduler-role-policies.json") as f:
    data = json.load(f)
trust = json.dumps(data["trust_policy"]).replace("ACCOUNT_ID", account_id)
perms = json.dumps(data["permissions_policy"]).replace("ACCOUNT_ID", account_id).replace("REGION", region)
open("/tmp/sched-trust.json", "w").write(trust)
open("/tmp/sched-perms.json", "w").write(perms)
PYEOF

SCHEDULER_ROLE_ARN=$(aws iam create-role \
  --role-name AgentCoreSchedulerRole-panw-stock-agent \
  --assume-role-policy-document file:///tmp/sched-trust.json \
  --query 'Role.Arn' --output text)

aws iam put-role-policy \
  --role-name AgentCoreSchedulerRole-panw-stock-agent \
  --policy-name invoke-panw-stock-agent \
  --policy-document file:///tmp/sched-perms.json

echo "Scheduler role: $SCHEDULER_ROLE_ARN"
sleep 10

# ============================================================
# 6. Schedules: daily summary + 15-minute intraday checks
# ============================================================
aws scheduler create-schedule \
  --name "${TICKER,,}-daily-summary" \
  --schedule-expression "cron(35 13 ? * MON-FRI *)" \
  --schedule-expression-timezone "UTC" \
  --flexible-time-window '{"Mode": "OFF"}' \
  --target "{
    \"Arn\": \"${AGENT_RUNTIME_ARN}\",
    \"RoleArn\": \"${SCHEDULER_ROLE_ARN}\",
    \"Input\": \"{\\\"mode\\\":\\\"daily_summary\\\",\\\"ticker\\\":\\\"${TICKER}\\\"}\"
  }" \
  --region "$REGION"

aws scheduler create-schedule \
  --name "${TICKER,,}-intraday-check" \
  --schedule-expression "rate(15 minutes)" \
  --flexible-time-window '{"Mode": "OFF"}' \
  --target "{
    \"Arn\": \"${AGENT_RUNTIME_ARN}\",
    \"RoleArn\": \"${SCHEDULER_ROLE_ARN}\",
    \"Input\": \"{\\\"mode\\\":\\\"check_alert\\\",\\\"ticker\\\":\\\"${TICKER}\\\"}\"
  }" \
  --region "$REGION"

echo ""
echo "Done. Two schedules created:"
echo "  - ${TICKER,,}-daily-summary   (9:35am ET weekdays)"
echo "  - ${TICKER,,}-intraday-check  (every 15 min, all day - see README note"
echo "    on narrowing this to market hours only)"
