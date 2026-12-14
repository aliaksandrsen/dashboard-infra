#!/usr/bin/env bash
set -euo pipefail

CLUSTER_NAME="${CLUSTER_NAME:-dashboard}"

echo "==> Удаление локального кластера k3d ($CLUSTER_NAME)..."
k3d cluster delete "$CLUSTER_NAME"
