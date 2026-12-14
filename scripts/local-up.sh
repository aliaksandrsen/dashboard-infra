#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPOS_DIR="$(cd "$INFRA_DIR/.." && pwd)"

SERVER_DIR="${SERVER_DIR:-$REPOS_DIR/dashboard-server}"
WEB_DIR="${WEB_DIR:-$REPOS_DIR/dashboard-web}"
CLUSTER_NAME="${CLUSTER_NAME:-dashboard}"
ENV_FILE="${ENV_FILE:-$SERVER_DIR/.env}"

if [[ ! -f "$ENV_FILE" ]]; then
  echo "Ошибка: не найден файл $ENV_FILE с DATABASE_URL и DATABASE_URL_UNPOOLED." >&2
  exit 1
fi

echo "==> Проверка локального кластера k3d ($CLUSTER_NAME)..."
if ! k3d cluster list | awk 'NR>1 {print $1}' | grep -qx "$CLUSTER_NAME"; then
  k3d cluster create "$CLUSTER_NAME" \
    --servers 1 \
    --agents 1 \
    -p "8080:80@loadbalancer" \
    --wait
else
  echo "Кластер $CLUSTER_NAME уже существует, переключаю kubeconfig..."
  k3d kubeconfig merge "$CLUSTER_NAME" --kubeconfig-switch-context
fi

echo "==> Сборка Docker-образа dashboard-server:local..."
docker build -t dashboard-server:local "$SERVER_DIR"

echo "==> Сборка Docker-образа dashboard-web:local..."
docker build \
  --build-arg VITE_API_URL="http://api.localhost:8080" \
  -t dashboard-web:local \
  "$WEB_DIR"

echo "==> Импорт образов в кластер k3d ($CLUSTER_NAME)..."
k3d image import dashboard-server:local dashboard-web:local -c "$CLUSTER_NAME"

echo "==> Создание namespace dashboard..."
kubectl apply -f "$INFRA_DIR/k8s/base/namespace.yaml"

echo "==> Обновление секрета dashboard-server-secret из .env (без вывода значений)..."
python3 - "$ENV_FILE" <<'PY' | kubectl -n dashboard apply -f -
import json
import sys

env_path = sys.argv[1]
values = {}
with open(env_path, "r", encoding="utf-8") as f:
    for raw in f:
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, val = line.split("=", 1)
        key = key.strip()
        val = val.strip()
        if len(val) >= 2 and ((val[0] == '"' and val[-1] == '"') or (val[0] == "'" and val[-1] == "'")):
            val = val[1:-1]
        values[key] = val

db_url = values.get("DATABASE_URL", "")
db_unpooled = values.get("DATABASE_URL_UNPOOLED") or db_url
stripe_key = values.get("STRIPE_SECRET_KEY") or "sk_test_local_placeholder"

if not db_url:
    sys.stderr.write("Ошибка: в .env отсутствует DATABASE_URL\n")
    sys.exit(1)

secret = {
    "apiVersion": "v1",
    "kind": "Secret",
    "metadata": {
        "name": "dashboard-server-secret",
        "namespace": "dashboard",
    },
    "type": "Opaque",
    "stringData": {
        "DATABASE_URL": db_url,
        "DATABASE_URL_UNPOOLED": db_unpooled,
        "STRIPE_SECRET_KEY": stripe_key,
    },
}
print(json.dumps(secret))
PY

echo "==> Применение манифестов k8s/overlays/local..."
kubectl apply -k "$INFRA_DIR/k8s/overlays/local"

echo "==> Ожидание готовности подов..."
kubectl -n dashboard rollout status deployment/valkey --timeout=120s
kubectl -n dashboard rollout status deployment/dashboard-server --timeout=180s
kubectl -n dashboard rollout status deployment/dashboard-web --timeout=120s

echo ""
echo "Готово! Локальный 2-нодовый кластер k3s поднят:"
echo "  Frontend: http://localhost:8080"
echo "  API live: http://api.localhost:8080/health/live"
echo "  API ready: http://api.localhost:8080/health/ready"
