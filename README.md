# PANW Stock Monitoring Agent

A Bedrock AgentCore agent that:
1. Sends you a daily message with the Palo Alto Networks (PANW) stock price.
2. Checks the price periodically during the day, and immediately alerts you
   if it has moved more than 5% from today's open (only once per breach per day).

## How it works

- **Agent runtime** (`app/agent.py`): a Strands agent with four tools. It doesn't
  poll on its own — it's invoked on demand, so an external scheduler wakes it up.
- **`get_stock_snapshot`**: fetches live price data via `yfinance`.
- **`send_notification`**: publishes to an SNS topic (email or SMS subscribers).
- **`already_alerted_today` / `mark_alerted_today`**: a small DynamoDB-backed
  dedupe check, so a 15-minute polling loop doesn't spam you every 15 minutes
  once the stock has already crossed 5%.
- **EventBridge Scheduler**: two schedules call the deployed agent —
  one once a day (`mode: daily_summary`), one every 15 minutes during market
  hours (`mode: check_alert`).

All the "should I actually notify right now" logic and message wording is left
to the agent's reasoning over the tool results, per your instructions — the
price fetching, sending, and dedupe are deterministic tools it calls.

## 1. Local setup

```bash
cd app
python3 -m venv .venv && source .venv/bin/activate
pip install -r requirements.txt
```

You'll also need, in your Bedrock console, Claude model access enabled in
your target region.

**Important CLI note:** there are currently two different AgentCore CLIs
floating around in docs/tutorials: the newer npm-based `@aws/agentcore` and
the older pip-installed `bedrock-agentcore-starter-toolkit`. As of today, the
npm CLI auto-creates its own execution role and **doesn't support attaching a
custom one** — but this agent needs custom permissions (SNS publish,
DynamoDB read/write). So this project uses the **starter toolkit**, which
supports `--execution-role` directly. It's already in `app/requirements.txt`.

## 2. Enable Bedrock model access (console)

1. AWS Console → **Bedrock** → **Model access** (left sidebar).
2. Click **Modify model access** (or **Enable specific models**).
3. Check **Anthropic Claude Sonnet 4** (or whichever Claude model you want
   the agent's reasoning to use).
4. Submit and wait for status to flip to **Access granted** (usually instant).
5. Confirm you're in the **same region** you'll deploy to — model access is
   per-region. This project defaults to `us-east-1`.

## 3. Create AWS resources step by step

Everything below is scripted in `infra/setup.sh`, but here's what each part
does and the console-equivalent, in case anything needs tweaking:

### 3a. SNS topic (console or CLI)
**Console:** SNS → **Topics** → **Create topic** → Standard → name it
`stock-agent-notifications` → Create. Then **Create subscription** → Protocol
`Email` → Endpoint your address → Create. Check your inbox and click
**Confirm subscription** — alerts silently fail until you do this.

**CLI:** first block of `infra/setup.sh`.

### 3b. DynamoDB dedupe table (console or CLI)
**Console:** DynamoDB → **Create table** → name `stock-agent-alert-state`,
partition key `alert_key` (String) → On-demand capacity → Create. Then table
→ **Additional settings** → **Time to Live** → attribute name `ttl` → Enable.

**CLI:** second block of `infra/setup.sh`.

### 3c. Agent execution role (the important one)
This is the role the deployed agent assumes at runtime — it needs permission
to call the Claude model, pull its own container image from ECR, write logs,
and (for this agent specifically) call `sns:Publish` and read/write the
DynamoDB table.

**Console:**
1. IAM → **Roles** → **Create role** → **Custom trust policy**.
2. Paste `infra/execution-trust-policy.json` (replace `ACCOUNT_ID`/`REGION`
   first, or use the CLI which does this substitution for you).
3. Name it `AgentCoreExecutionRole-panw-stock-agent` → Create.
4. Open the role → **Add permissions** → **Create inline policy** → JSON tab
   → paste `infra/execution-permissions-policy.json` (again with
   `ACCOUNT_ID`/`REGION` substituted) → name it `panw-stock-agent-permissions`
   → Create.

**CLI:** section 3 of `infra/setup.sh` does the substitution and creation for
you and prints the resulting role ARN.

## 4. Configure environment variables (local testing only)

```bash
export SNS_TOPIC_ARN="arn:aws:sns:us-east-1:ACCOUNT_ID:stock-agent-notifications"
export ALERT_STATE_TABLE="stock-agent-alert-state"
```

## 5. Test locally

```bash
cd app
python agent.py &
agentcore invoke '{"mode":"daily_summary","ticker":"PANW"}'
agentcore invoke '{"mode":"check_alert","ticker":"PANW"}'
```
You should see an email land for the `daily_summary` call. The `check_alert`
call will usually be a no-op unless PANW happens to be moving >5% right now.

## 6. Deploy to Bedrock AgentCore

From the `app/` directory:

```bash
agentcore configure --entrypoint agent.py --name panw_stock_agent \
  --execution-role <EXEC_ROLE_ARN_FROM_STEP_3c> --region us-east-1

agentcore launch --env SNS_TOPIC_ARN=<TOPIC_ARN_FROM_STEP_3a> \
  --env ALERT_STATE_TABLE=stock-agent-alert-state
```

`agentcore configure` writes a `.bedrock_agentcore.yaml` with these settings
so you don't have to repeat the flags on future launches. `agentcore launch`
builds a container (via AWS CodeBuild — no local Docker required), pushes it
to ECR, and creates the AgentCore Runtime resource. This takes a few minutes.

**Get the runtime ARN** once it's done:
```bash
agentcore status
```
Copy the **Agent Runtime ARN** — you need it for scheduling.

**Verify in the console:** Bedrock → **AgentCore** → **Runtime** — you should
see `panw_stock_agent` listed as Active. You can also invoke it manually here
via the built-in test console.

**Test the deployed agent:**
```bash
agentcore invoke '{"mode":"daily_summary","ticker":"PANW"}'
```

## 7. Set up the EventBridge Scheduler role

EventBridge Scheduler needs its own role — separate from the agent's
execution role — trusted by `scheduler.amazonaws.com`, permitted to call
`bedrock-agentcore:InvokeAgentRuntime` on your specific agent.

**Console:**
1. IAM → **Roles** → **Create role** → **Custom trust policy** → paste the
   `trust_policy` object from `infra/scheduler-role-policies.json`
   (substitute `ACCOUNT_ID`).
2. Name it `AgentCoreSchedulerRole-panw-stock-agent` → Create.
3. Add an inline policy using the `permissions_policy` object from the same
   file (substitute `ACCOUNT_ID`/`REGION`).

**CLI:** section 5 of `infra/setup.sh`.

## 8. Create the two schedules

**Console:** EventBridge → **Scheduler** → **Create schedule**.

*Daily summary:*
- Name: `panw-daily-summary`
- Schedule type: **Cron-based** → `35 13 ? * MON-FRI *` (9:35am ET, adjust
  for your timezone/DST preference — EventBridge cron is UTC unless you set
  a schedule timezone).
- Target: **Templated targets** likely won't list AgentCore yet → use
  **Other → API destination** isn't right either; use the **AWS SDK** target
  type, select service `Bedrock AgentCore`, API `InvokeAgentRuntime`.
- Input (JSON): `{"mode":"daily_summary","ticker":"PANW"}`
- Execution role: the scheduler role from step 7.

*Intraday check:*
- Name: `panw-intraday-check`
- Schedule type: **Rate-based** → every `15` minutes.
- Same target/role, Input: `{"mode":"check_alert","ticker":"PANW"}`.

**CLI (faster, does both):** section 6 of `infra/setup.sh` — this is the
easiest path since the console's "AWS SDK target" flow has several dropdowns
to get exactly right.

## 9. Confirm it end-to-end

- Check email for the SNS subscription confirmation (step 3a) if you haven't already.
- Bedrock console → AgentCore → Runtime → your agent → **Observability/Logs**
  tab, or CloudWatch Logs group `/aws/bedrock-agentcore/...`, to watch
  invocations as the schedules fire.
- EventBridge Scheduler console → your two schedules → check **Next
  invocation** time and, after it fires, that no errors appear in its
  associated CloudWatch metrics.

## Notes and caveats

- **`yfinance`** scrapes/uses an unofficial Yahoo Finance data path — it's
  free and reliable enough for personal alerting, but not SLA-backed. For
  something you depend on more heavily, swap `tools/stock.py` for a paid
  provider (Alpha Vantage, Twelve Data, Finnhub) with an API key.
- **Weekends/holidays**: markets are closed, so `open`/`price` will be equal
  and nothing will trigger — harmless no-op runs. If you want to skip API
  calls entirely on those days, add a market-calendar check before invoking.
- **5% threshold**: currently hardcoded in the agent's instructions in
  `app/agent.py` — change the "5" there (and update `INSTRUCTIONS`) to adjust.
- **SMS instead of/alongside email**: subscribe a phone number to the same
  SNS topic (`aws sns subscribe --protocol sms --notification-endpoint +1...`).
- **Costs**: this is intentionally cheap — DynamoDB and SNS usage here are
  pennies/month, and the agent only runs (and calls the LLM) when invoked,
  roughly daily-summary once + ~26 checks/day on a 15-min interval.
