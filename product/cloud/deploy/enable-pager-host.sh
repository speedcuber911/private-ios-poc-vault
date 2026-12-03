#!/usr/bin/env bash
# Enable the Relay On-Call Pager on poc-ec2 (i-03d1fee09ecf3b1ed):
#   1. Idempotently sets RELAY_PAGER_SNS_TOPIC_ARNS in /etc/relay-cloud/env
#      (preserving all existing secrets and 0640 root:relaycloud ownership).
#   2. Backs up and re-renders /etc/nginx/sites-available/relay-cloud from the
#      active release template (adds /webhooks/aws-sns 256k + burst=200),
#      tests nginx syntax (rolling back automatically on failure), and reloads.
#   3. Restarts relay-cloud and verifies /healthz and /webhooks/aws-sns.
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Run this script as root (e.g. via sudo or SSM)." >&2
  exit 1
fi

RELAY_DOMAIN="${RELAY_DOMAIN:-relay.ai-rocket-experiments.com}"
RELAY_UPSTREAM="${RELAY_UPSTREAM:-127.0.0.1:8790}"
ENV_PATH="${RELAY_ENV_PATH:-/etc/relay-cloud/env}"
NGINX_SITE="${RELAY_NGINX_SITE:-/etc/nginx/sites-available/relay-cloud}"
NGINX_BACKUP_DIR="${RELAY_NGINX_BACKUP_DIR:-/var/backups/relay-cloud/nginx}"
RELEASE_DIR="${RELAY_RELEASE_DIR:-/opt/relay-cloud/current}"

DEFAULT_TOPIC_ARNS="arn:aws:sns:ap-south-1:507121383669:rocketizer-ops-alerts,arn:aws:sns:ap-south-1:507121383669:maya-ops-alerts,arn:aws:sns:ap-south-1:507121383669:rocketizer-assistant-launch-alerts,arn:aws:sns:us-east-1:507121383669:rocketizer-assistant-health-alerts,arn:aws:sns:ap-south-1:507121383669:rocketizer-cost-guardrails"
TOPIC_ARNS="${RELAY_PAGER_SNS_TOPIC_ARNS:-$DEFAULT_TOPIC_ARNS}"

if [[ ! -f "$ENV_PATH" ]]; then
  echo "Missing $ENV_PATH — install relay-cloud first." >&2
  exit 1
fi
if [[ ! -x "$RELEASE_DIR/deploy/configure-nginx.py" ]]; then
  echo "Missing $RELEASE_DIR/deploy/configure-nginx.py — deploy relay-cloud release first." >&2
  exit 1
fi

# 1. Atomically update RELAY_PAGER_SNS_TOPIC_ARNS without printing any secret values.
ENV_PATH="$ENV_PATH" TOPIC_ARNS="$TOPIC_ARNS" CRITICAL_FLAG="${RELAY_PAGER_CRITICAL_ALERTS:-}" \
python3 - <<'PY'
import os
import tempfile
from pathlib import Path

env_path = Path(os.environ["ENV_PATH"])
topic_arns = os.environ["TOPIC_ARNS"].strip()
critical_flag = os.environ.get("CRITICAL_FLAG", "").strip()

lines = env_path.read_text(encoding="utf-8").splitlines()
out = []
saw_topics = False
saw_critical = False
for line in lines:
    if line.startswith("RELAY_PAGER_SNS_TOPIC_ARNS="):
        out.append(f"RELAY_PAGER_SNS_TOPIC_ARNS={topic_arns}")
        saw_topics = True
    elif critical_flag and line.startswith("RELAY_PAGER_CRITICAL_ALERTS="):
        out.append(f"RELAY_PAGER_CRITICAL_ALERTS={critical_flag}")
        saw_critical = True
    else:
        out.append(line)

if not saw_topics:
    out.append(f"RELAY_PAGER_SNS_TOPIC_ARNS={topic_arns}")
if critical_flag and not saw_critical:
    out.append(f"RELAY_PAGER_CRITICAL_ALERTS={critical_flag}")

fd, tmp = tempfile.mkstemp(prefix=".env.", dir=env_path.parent)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        handle.write("\n".join(out) + "\n")
    os.chmod(tmp, 0o640)
    os.replace(tmp, env_path)
finally:
    if os.path.exists(tmp):
        os.unlink(tmp)
PY
chown root:relaycloud "$ENV_PATH"
chmod 0640 "$ENV_PATH"
echo "Updated RELAY_PAGER_SNS_TOPIC_ARNS in $ENV_PATH"

# 2. Backup + re-render nginx vhost with automatic rollback on nginx -t failure.
install -d -m 0750 -o root -g root "$NGINX_BACKUP_DIR"
stamp="$(date -u +%Y%m%dT%H%M%SZ)"
backup_file=""
if [[ -f "$NGINX_SITE" ]]; then
  backup_file="$NGINX_BACKUP_DIR/relay-cloud.$stamp.bak"
  cp -a "$NGINX_SITE" "$backup_file"
  echo "Backed up nginx vhost to $backup_file"
fi

python3 "$RELEASE_DIR/deploy/configure-nginx.py" \
  --domain "$RELAY_DOMAIN" \
  --upstream "$RELAY_UPSTREAM" \
  --output "$NGINX_SITE"

if ! nginx -t; then
  echo "nginx -t failed; restoring previous vhost." >&2
  if [[ -n "$backup_file" && -f "$backup_file" ]]; then
    cp -a "$backup_file" "$NGINX_SITE"
    nginx -t || true
  fi
  exit 1
fi
systemctl reload nginx
echo "Reloaded nginx with /webhooks/aws-sns location."

# 3. Restart relay-cloud and verify local health + webhook readiness.
systemctl restart relay-cloud
for _ in {1..20}; do
  if curl -fsS "http://$RELAY_UPSTREAM/healthz" >/dev/null; then
    break
  fi
  sleep 1
done
curl -fsS "http://$RELAY_UPSTREAM/healthz" >/dev/null

webhook_status="$(curl -sS -o /dev/null -w '%{http_code}' \
  -X POST \
  -H 'Content-Type: text/plain; charset=UTF-8' \
  -d '{}' \
  "http://$RELAY_UPSTREAM/webhooks/aws-sns")"
if [[ "$webhook_status" != "400" && "$webhook_status" != "403" ]]; then
  echo "Expected 400/403 on empty SNS probe, got HTTP $webhook_status (is RELAY_PAGER_SNS_TOPIC_ARNS loaded?)" >&2
  exit 1
fi

echo "Relay pager enabled on host (local /healthz=200, /webhooks/aws-sns probe=$webhook_status)."
