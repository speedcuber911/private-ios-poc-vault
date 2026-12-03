#!/usr/bin/env bash
# Tier-1 AWS wiring for the Relay On-Call Pager (account 507121383669):
#   1. Subscribes all 5 live alert SNS topics to
#      https://relay.ai-rocket-experiments.com/webhooks/aws-sns
#      with a 20-minute exponential-backoff DeliveryPolicy (leaves Gmail subs intact).
#   2. Adds poc-ec2 (i-03d1fee09ecf3b1ed) CloudWatch alarms in ap-south-1
#      (EC2 Auto-Recovery on system check failure, instance check failure, high CPU).
#   3. Adds a us-east-1 Route 53 HTTPS /healthz probe + CloudWatch alarm for
#      https://relay.ai-rocket-experiments.com/healthz -> Gmail (independent of poc-ec2).
#
# Usage:
#   bash setup-pager-aws.sh --dry-run   # Read-only preview of planned changes
#   bash setup-pager-aws.sh             # Apply all Tier-1 resources idempotently
#   bash setup-pager-aws.sh --verify    # Read-only audit of live state
set -euo pipefail

MODE="apply"
case "${1:-}" in
  "") ;;
  --dry-run) MODE="dry-run" ;;
  --verify) MODE="verify" ;;
  -h|--help)
    sed -n '2,15p' "$0"
    exit 0
    ;;
  *)
    echo "Unknown argument: $1 (expected --dry-run, --verify, or none)" >&2
    exit 2
    ;;
esac

ACCOUNT_ID="${RELAY_AWS_ACCOUNT_ID:-507121383669}"
RELAY_DOMAIN="${RELAY_DOMAIN:-relay.ai-rocket-experiments.com}"
WEBHOOK_URL="https://${RELAY_DOMAIN}/webhooks/aws-sns"
POC_INSTANCE_ID="${RELAY_POC_INSTANCE_ID:-i-03d1fee09ecf3b1ed}"
PRIMARY_REGION="${RELAY_PRIMARY_REGION:-ap-south-1}"
HEALTH_REGION="us-east-1"

OPS_TOPIC="arn:aws:sns:${PRIMARY_REGION}:${ACCOUNT_ID}:rocketizer-ops-alerts"
MAYA_TOPIC="arn:aws:sns:${PRIMARY_REGION}:${ACCOUNT_ID}:maya-ops-alerts"
LAUNCH_TOPIC="arn:aws:sns:${PRIMARY_REGION}:${ACCOUNT_ID}:rocketizer-assistant-launch-alerts"
COST_TOPIC="arn:aws:sns:${PRIMARY_REGION}:${ACCOUNT_ID}:rocketizer-cost-guardrails"
HEALTH_TOPIC="arn:aws:sns:${HEALTH_REGION}:${ACCOUNT_ID}:rocketizer-assistant-health-alerts"

TOPICS=(
  "${PRIMARY_REGION}|${OPS_TOPIC}"
  "${PRIMARY_REGION}|${MAYA_TOPIC}"
  "${PRIMARY_REGION}|${LAUNCH_TOPIC}"
  "${HEALTH_REGION}|${HEALTH_TOPIC}"
  "${PRIMARY_REGION}|${COST_TOPIC}"
)

# ~21 minute exponential backoff window (2 immediate + 3x5s + 12 exponential + 8x120s)
# so poc-ec2 reboots or deploy restarts drop zero alerts.
DELIVERY_POLICY_JSON='{"healthyRetryPolicy":{"minDelayTarget":5,"maxDelayTarget":120,"numRetries":25,"numMaxDelayRetries":8,"numNoDelayRetries":2,"numMinDelayRetries":3,"backoffFunction":"exponential"},"throttlePolicy":{"maxReceivesPerSecond":20},"requestPolicy":{"headerContentType":"text/plain; charset=UTF-8"}}'

actual_account="$(aws sts get-caller-identity --query Account --output text)"
if [[ "$actual_account" != "$ACCOUNT_ID" ]]; then
  echo "Refusing to run: AWS CLI is authenticated to account $actual_account, expected $ACCOUNT_ID." >&2
  exit 1
fi
echo "AWS identity: $(aws sts get-caller-identity --query Arn --output text) (mode=$MODE)"

find_existing_sub() {
  local region="$1" topic="$2"
  aws sns list-subscriptions-by-topic \
    --region "$region" \
    --topic-arn "$topic" \
    --query "Subscriptions[?Protocol=='https' && Endpoint=='${WEBHOOK_URL}'].SubscriptionArn | [0]" \
    --output text 2>/dev/null || echo "None"
}

find_health_check_id() {
  aws route53 list-health-checks \
    --query "HealthChecks[?HealthCheckConfig.Type=='HTTPS' && HealthCheckConfig.FullyQualifiedDomainName=='${RELAY_DOMAIN}' && HealthCheckConfig.ResourcePath=='/healthz'].Id | [0]" \
    --output text 2>/dev/null || echo "None"
}

if [[ "$MODE" == "apply" ]]; then
  probe_code="$(curl -sS -o /dev/null -w '%{http_code}' \
    -X POST \
    -H 'Content-Type: text/plain; charset=UTF-8' \
    -d '{}' \
    "$WEBHOOK_URL")"
  if [[ "$probe_code" != "400" && "$probe_code" != "403" ]]; then
    echo "Pre-flight failed: POST $WEBHOOK_URL returned HTTP $probe_code (expected 400/403)." >&2
    echo "Deploy relay-cloud and run enable-pager-host.sh on $POC_INSTANCE_ID before subscribing SNS." >&2
    exit 1
  fi
  echo "Pre-flight OK: POST $WEBHOOK_URL answered HTTP $probe_code."
fi

echo ""
echo "=== 1. SNS HTTPS Subscriptions (20m DeliveryPolicy; Gmail subs preserved) ==="
for entry in "${TOPICS[@]}"; do
  region="${entry%%|*}"
  topic="${entry#*|}"
  existing="$(find_existing_sub "$region" "$topic")"

  if [[ "$MODE" == "verify" ]]; then
    if [[ "$existing" == "None" || -z "$existing" ]]; then
      echo "  [MISSING] $topic"
    elif [[ "$existing" == "PendingConfirmation" ]]; then
      echo "  [PENDING] $topic"
    else
      retries="$(aws sns get-subscription-attributes --region "$region" --subscription-arn "$existing" \
        --query 'Attributes.DeliveryPolicy' --output text 2>/dev/null | python3 -c 'import json,sys; s=sys.stdin.read().strip(); print(json.loads(s).get("healthyRetryPolicy",{}).get("numRetries","default") if s and s!="None" else "default")')"
      echo "  [OK] $topic -> confirmed (numRetries=$retries)"
    fi
    continue
  fi

  if [[ "$MODE" == "dry-run" ]]; then
    if [[ "$existing" == "None" || -z "$existing" || "$existing" == "PendingConfirmation" ]]; then
      echo "  [PLAN] Subscribe $topic -> $WEBHOOK_URL (25-retry exponential DeliveryPolicy)"
    else
      echo "  [PLAN] Update DeliveryPolicy on existing sub $existing"
    fi
    continue
  fi

  if [[ "$existing" == "None" || -z "$existing" || "$existing" == "PendingConfirmation" ]]; then
    attrs_json="$(DELIVERY_POLICY_JSON="$DELIVERY_POLICY_JSON" python3 -c 'import json,os; print(json.dumps({"DeliveryPolicy": os.environ["DELIVERY_POLICY_JSON"]}))')"
    aws sns subscribe \
      --region "$region" \
      --topic-arn "$topic" \
      --protocol https \
      --notification-endpoint "$WEBHOOK_URL" \
      --attributes "$attrs_json" >/dev/null
    sub_arn="PendingConfirmation"
    for _ in $(seq 1 10); do
      sleep 1.5
      sub_arn="$(find_existing_sub "$region" "$topic")"
      if [[ "$sub_arn" != "None" && "$sub_arn" != "PendingConfirmation" && -n "$sub_arn" ]]; then
        break
      fi
    done
    if [[ "$sub_arn" == "PendingConfirmation" || "$sub_arn" == "None" || -z "$sub_arn" ]]; then
      echo "  [WARN] $topic is still PendingConfirmation — check relay-cloud journal on $POC_INSTANCE_ID." >&2
    else
      echo "  [SUBSCRIBED] $topic -> $sub_arn"
    fi
  else
    aws sns set-subscription-attributes \
      --region "$region" \
      --subscription-arn "$existing" \
      --attribute-name DeliveryPolicy \
      --attribute-value "$DELIVERY_POLICY_JSON"
    echo "  [UPDATED] DeliveryPolicy on $existing"
  fi
done

echo ""
echo "=== 2. poc-ec2 ($POC_INSTANCE_ID) CloudWatch Watchdog & EC2 Auto-Recovery ==="
if [[ "$MODE" == "verify" ]]; then
  aws cloudwatch describe-alarms --region "$PRIMARY_REGION" \
    --alarm-names relay-poc-ec2-system-status-recover relay-poc-ec2-instance-status-failed relay-poc-ec2-cpu-high \
    --query 'MetricAlarms[].{Name:AlarmName,State:StateValue,Actions:AlarmActions}' --output table
elif [[ "$MODE" == "dry-run" ]]; then
  echo "  [PLAN] Put alarm relay-poc-ec2-system-status-recover (StatusCheckFailed_System >= 1 for 2m -> ec2:recover + $OPS_TOPIC)"
  echo "  [PLAN] Put alarm relay-poc-ec2-instance-status-failed (StatusCheckFailed_Instance >= 1 for 2m -> $OPS_TOPIC)"
  echo "  [PLAN] Put alarm relay-poc-ec2-cpu-high (CPUUtilization >= 90% for 15m -> $OPS_TOPIC)"
else
  aws cloudwatch put-metric-alarm \
    --region "$PRIMARY_REGION" \
    --alarm-name relay-poc-ec2-system-status-recover \
    --alarm-description "Relay control plane (poc-ec2) failed AWS system status check; triggering EC2 Auto-Recovery." \
    --namespace AWS/EC2 \
    --metric-name StatusCheckFailed_System \
    --dimensions "Name=InstanceId,Value=${POC_INSTANCE_ID}" \
    --statistic Maximum \
    --period 60 \
    --evaluation-periods 2 \
    --threshold 1 \
    --comparison-operator GreaterThanOrEqualToThreshold \
    --treat-missing-data notBreaching \
    --alarm-actions "arn:aws:automate:${PRIMARY_REGION}:ec2:recover" "$OPS_TOPIC" \
    --ok-actions "$OPS_TOPIC"

  aws cloudwatch put-metric-alarm \
    --region "$PRIMARY_REGION" \
    --alarm-name relay-poc-ec2-instance-status-failed \
    --alarm-description "Relay control plane (poc-ec2) failed instance reachability check for 2 minutes." \
    --namespace AWS/EC2 \
    --metric-name StatusCheckFailed_Instance \
    --dimensions "Name=InstanceId,Value=${POC_INSTANCE_ID}" \
    --statistic Maximum \
    --period 60 \
    --evaluation-periods 2 \
    --threshold 1 \
    --comparison-operator GreaterThanOrEqualToThreshold \
    --treat-missing-data notBreaching \
    --alarm-actions "$OPS_TOPIC" \
    --ok-actions "$OPS_TOPIC"

  aws cloudwatch put-metric-alarm \
    --region "$PRIMARY_REGION" \
    --alarm-name relay-poc-ec2-cpu-high \
    --alarm-description "Relay control plane (poc-ec2) CPU >= 90% for 15 minutes." \
    --namespace AWS/EC2 \
    --metric-name CPUUtilization \
    --dimensions "Name=InstanceId,Value=${POC_INSTANCE_ID}" \
    --statistic Average \
    --period 300 \
    --evaluation-periods 3 \
    --threshold 90 \
    --comparison-operator GreaterThanOrEqualToThreshold \
    --treat-missing-data notBreaching \
    --alarm-actions "$OPS_TOPIC" \
    --ok-actions "$OPS_TOPIC"
  echo "  [OK] Configured 3 poc-ec2 CloudWatch alarms (including EC2 Auto-Recovery)."
fi

echo ""
echo "=== 3. External us-east-1 Route 53 /healthz Probe -> Gmail (Zero poc-ec2 Dependency) ==="
hc_id="$(find_health_check_id)"
if [[ "$MODE" == "verify" ]]; then
  echo "  Route 53 HealthCheckId for https://${RELAY_DOMAIN}/healthz: ${hc_id}"
  aws cloudwatch describe-alarms --region "$HEALTH_REGION" \
    --alarm-names relay-control-plane-healthz-probe \
    --query 'MetricAlarms[].{Name:AlarmName,State:StateValue,Actions:AlarmActions}' --output table
elif [[ "$MODE" == "dry-run" ]]; then
  if [[ "$hc_id" == "None" || -z "$hc_id" ]]; then
    echo "  [PLAN] Create Route 53 HTTPS health check for https://${RELAY_DOMAIN}:443/healthz (30s, threshold 3)"
  else
    echo "  [PLAN] Reuse existing Route 53 health check $hc_id"
  fi
  echo "  [PLAN] Put us-east-1 CloudWatch alarm relay-control-plane-healthz-probe -> $HEALTH_TOPIC (emails Gmail)"
else
  if [[ "$hc_id" == "None" || -z "$hc_id" ]]; then
    caller_ref="relay-healthz-$(date -u +%Y%m%d%H%M%S)"
    hc_id="$(aws route53 create-health-check \
      --caller-reference "$caller_ref" \
      --health-check-config "Type=HTTPS,FullyQualifiedDomainName=${RELAY_DOMAIN},Port=443,ResourcePath=/healthz,RequestInterval=30,FailureThreshold=3,EnableSNI=true" \
      --query 'HealthCheck.Id' --output text)"
    aws route53 change-tags-for-resource \
      --resource-type healthcheck \
      --resource-id "$hc_id" \
      --add-tags Key=Name,Value=relay-control-plane-healthz Key=Service,Value=relay-cloud
    echo "  [CREATED] Route 53 health check $hc_id"
  else
    echo "  [EXISTS] Route 53 health check $hc_id"
  fi

  aws cloudwatch put-metric-alarm \
    --region "$HEALTH_REGION" \
    --alarm-name relay-control-plane-healthz-probe \
    --alarm-description "External Route 53 HTTPS probe of https://${RELAY_DOMAIN}/healthz failed. Relay control plane may be down (Gmail alert independent of poc-ec2)." \
    --namespace AWS/Route53 \
    --metric-name HealthCheckStatus \
    --dimensions "Name=HealthCheckId,Value=${hc_id}" \
    --statistic Minimum \
    --period 60 \
    --evaluation-periods 2 \
    --threshold 1 \
    --comparison-operator LessThanThreshold \
    --treat-missing-data breaching \
    --alarm-actions "$HEALTH_TOPIC" \
    --ok-actions "$HEALTH_TOPIC"
  echo "  [OK] Configured us-east-1 alarm relay-control-plane-healthz-probe -> $HEALTH_TOPIC."
fi
