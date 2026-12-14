# dashboard-infra

> **Language:** **English** | [Русский](README.ru.md)

Portable Infrastructure as Code (IaC) for the **Dashboard** project (`dashboard-web` + `dashboard-server`) running on a **2-node k3s cluster**, using an external **Neon PostgreSQL** database, an in-cluster **Valkey** cache, and **Traefik Ingress**.

---

## Architecture

### Option 1 (Default): Traefik Ingress + Cloudflare Proxy + Origin Certificate (15 years)

```text
User
  │
  ▼
Cloudflare (DNS + SSL + WAF + Edge Static Caching)
  │ (Firewall port 443 open ONLY to Cloudflare IPs)
  ▼
┌─────────────────────────── k3s (2 nodes) ──────────────────────────┐
│  Traefik Ingress (built into k3s, TLS: Cloudflare Origin Cert)     │
│    ├── dashboard.example.com     ──► dashboard-web (nginx, 2 pods) │
│    └── api.dashboard.example.com ──► dashboard-server (NestJS)     │
│                                          ├──► valkey (in-cluster)  │
│                                          └──► Neon PostgreSQL      │
└────────────────────────────────────────────────────────────────────┘
```

### Option 2 (Alternative without Cloudflare): Traefik Ingress + Let's Encrypt (`cert-manager`)

```text
User ──► [ports 80/443 open to all] ──► Traefik Ingress (TLS: Let's Encrypt) ──► Pods
```

### Repository Structure

```text
dashboard-infra/
├── terraform/
│   └── digitalocean/     # Layer 1: 2 VPS nodes, VPC 10.10.0.0/24, Firewall, auto-generated inventory.ini
├── ansible/              # Layer 2: Ubuntu setup + k3s server/agent install + kubeconfig fetch
├── k8s/                  # Layer 3: Kubernetes Kustomize manifests
│   ├── base/             #   shared resources (dashboard-server, dashboard-web, valkey, ConfigMap)
│   └── overlays/
│       ├── local/        #   local 2-node k3d cluster on macOS (Traefik Ingress on localhost:8080)
│       └── prod/         #   production (ghcr.io images + dashboard-prod Ingress with TLS)
└── scripts/              # local-up.sh and local-down.sh for quick local startup
```

---

## Neon Free Tier Optimization & Kubernetes Probes Strategy

Recommended Neon project settings (`<your-neon-project-id>`, Postgres 18):
- **Compute size:** fixed **`0.25 CU`** (`autoscaling_limit_min_cu = 0.25`, `autoscaling_limit_max_cu = 0.25`) — on the Free plan limit (100 CU-hours/month) this yields **400 active hours per month** instead of 50 hours when autoscaling up to 2 CU.
- **Scale-to-zero:** `suspend_timeout_seconds = 0` (Free plan default — compute suspends automatically after **5 minutes** of inactivity).
- **History retention:** `history_retention_seconds = 0` (Instant Restore history disabled to minimize storage consumption).

### Why Kubernetes Probes Are Configured Differently (`startupProbe` vs `readinessProbe`)

`dashboard-server` exposes two health endpoints (`src/health/health.controller.ts`):
- `GET /health/ready` — performs a real `pingCheck` against **Neon PostgreSQL** and **Valkey**.
- `GET /health/live` — returns `{ status: "ok" }` from memory **without touching the database**.

In a standard Kubernetes setup, `readinessProbe` hits `/health/ready` every 10 seconds. With Neon Free Tier that causes a problem: every 10 seconds the 5-minute idle timer resets, **the database never goes to sleep**, and it burns all 400 hours in ~16.6 days even with zero user traffic.

To avoid this, [`k8s/base/dashboard-server.yaml`](k8s/base/dashboard-server.yaml) uses the following probe split:

| Probe | Endpoint | Behavior | Purpose |
|---|---|---|---|
| `startupProbe` | `/health/ready` | Runs **only at pod startup** (`periodSeconds: 5`, `failureThreshold: 18`), then stops permanently | Ensures on deploy that the pod can actually reach Neon and Valkey |
| `readinessProbe` | `/health/live` | Checks the NestJS process every 10s **without querying Neon** | Lets Neon suspend after 5 minutes of inactivity |
| `livenessProbe` | `/health/live` | Checks every 20s that Node.js is responsive | Restarts a stuck pod without waking the database |

### Splitting `DATABASE_URL` and `DATABASE_URL_UNPOOLED`

Neon provides two connection strings:
- **`DATABASE_URL`** (with `-pooler` suffix, routed through PgBouncer in `transaction` mode) — used by the main `dashboard-server` container for normal HTTP traffic.
- **`DATABASE_URL_UNPOOLED`** (direct connection, without `-pooler`) — used only by the `prisma-migrate` `initContainer` to safely run `prisma migrate deploy` (since Prisma Migrate relies on session locks and prepared statements).

---

## Scaling Caveat for `dashboard-server`

Currently `replicas: 1` in [`k8s/base/dashboard-server.yaml`](k8s/base/dashboard-server.yaml).
`dashboard-server` runs an embedded `@nestjs/schedule` cron job (`STRIPE_SYNC_CRON`, daily at `00:05 America/New_York` by default). Increasing `replicas > 1` will execute that job simultaneously on every replica. Before scaling the API to 2+ replicas, either add a distributed lock via Valkey or extract the sync task into a Kubernetes `CronJob`.

*(Meanwhile, `dashboard-web` already runs with `replicas: 2` and `podAntiAffinity`, spreading across both cluster nodes.)*

---

## Local Quickstart on macOS (`k3d` = 2-node `k3s`)

Prerequisites: `docker`, `kubectl`, `k3d`, and a populated `../dashboard-server/.env` file (containing Neon `DATABASE_URL` and `DATABASE_URL_UNPOOLED`).

```bash
./scripts/local-up.sh
```

The script will:
1. Create a 2-node `k3d` cluster named `dashboard` (`1 server + 1 agent`) exposing port `8080`.
2. Build `dashboard-server:local` and `dashboard-web:local` (`VITE_API_URL=http://api.localhost:8080`).
3. Import both images into `k3d`.
4. Safely create `dashboard-server-secret` from `../dashboard-server/.env` (without printing secret values).
5. Apply `kubectl apply -k k8s/overlays/local` and wait for all deployments to roll out.

Verification:
- Frontend in browser: `http://localhost:8080`
- API live: `http://api.localhost:8080/health/live`
- API ready: `http://api.localhost:8080/health/ready`
- Cluster status:
  ```bash
  kubectl get nodes
  kubectl get pods -n dashboard -o wide
  ```

Tear down the local cluster:
```bash
./scripts/local-down.sh
```

---

## Rehearsing Ansible on Local Ubuntu VMs (`Multipass`) — Optional

If you want to rehearse **Ansible** against clean Ubuntu servers before provisioning cloud VPS instances (instead of VirtualBox, which performs poorly on Apple Silicon):

```bash
brew install --cask multipass
multipass launch 24.04 --name k3s-node-1 --cpus 2 --memory 2G --disk 15G
multipass launch 24.04 --name k3s-node-2 --cpus 2 --memory 2G --disk 15G
multipass list   # check local IPs
```
Add your public SSH key to `~/.ssh/authorized_keys` inside both VMs, copy `ansible/inventory.example.ini` to `ansible/inventory.ini` with those IPs and `ansible_user=ubuntu`, then run:
```bash
cd ansible
ansible-playbook -i inventory.ini site.yml
```

---

## Cloud Deployment & Fast DigitalOcean Account Migration

Re-deploying from scratch onto a new DigitalOcean account (or fresh cluster) takes 5–10 minutes:

### 1. Layer 1 — Provision 2 VPS Nodes, VPC, and Firewall (`Terraform`)
```bash
cd terraform/digitalocean
cp terraform.tfvars.example terraform.tfvars
# Put your new do_token in terraform.tfvars (or export TF_VAR_do_token="...")
terraform init
terraform apply
```
Terraform automatically generates `ansible/inventory.ini` with the public and private IPs of both droplets.

### 2. Layer 2 — Install `k3s` on Both Nodes (`Ansible`)
```bash
cd ../../ansible
ansible-playbook -i inventory.ini site.yml
```
Ansible installs `k3s server` (with built-in Traefik Ingress), joins `k3s agent` over the private VPC `10.10.0.0/24`, and downloads `kubeconfig.yaml` to the root of `dashboard-infra`.

Verify:
```bash
export KUBECONFIG="$(pwd)/../kubeconfig.yaml"
kubectl get nodes
```

### 3. Layer 3 — Deploy the Application (Option 1: Cloudflare Proxy + Origin Certificate)

1. Update the domain placeholders `dashboard.example.com` / `api.dashboard.example.com` (and `ghcr.io/...` images if needed) in `k8s/overlays/prod/ingress.yaml` and `k8s/overlays/prod/kustomization.yaml`.
2. In the Cloudflare dashboard (`SSL/TLS → Origin Server`), generate a **15-year Origin Certificate** and save it locally as `origin.pem` and `origin.key` (`*.pem` and `*.key` are ignored in `.gitignore`).
3. Set Cloudflare **`SSL/TLS → Overview → Full (Strict)`**.
4. In Cloudflare DNS, add two proxied `A` records (orange cloud enabled) pointing to the server public IP (`k3s_server_public_ip` from `terraform output`):
   - `dashboard` → `<k3s_server_public_ip>`
   - `api.dashboard` → `<k3s_server_public_ip>`
5. Create the secrets and apply the production overlay:

```bash
kubectl apply -f k8s/base/namespace.yaml

# Application secret (Neon + Stripe)
kubectl -n dashboard create secret generic dashboard-server-secret \
  --from-literal=DATABASE_URL='...' \
  --from-literal=DATABASE_URL_UNPOOLED='...' \
  --from-literal=STRIPE_SECRET_KEY='...'

# 15-year Cloudflare Origin Certificate for Traefik Ingress
kubectl -n dashboard create secret tls cloudflare-origin-tls \
  --cert=origin.pem \
  --key=origin.key

# Deploy the cluster manifests
kubectl apply -k k8s/overlays/prod
```

---

### Option 2 (Alternative without Cloudflare): Traefik Ingress + Let's Encrypt (`cert-manager`)

Use this option if you want zero dependency on Cloudflare Proxy (or if your audience is in regions with restricted Cloudflare connectivity):

1. **Terraform Firewall (`terraform/digitalocean/main.tf`):** open ports `80` (required for Let's Encrypt HTTP-01 challenge) and `443` to `["0.0.0.0/0", "::/0"]` instead of `local.cloudflare_ips`.
2. **DNS:** point `A` records for `dashboard.example.com` and `api.dashboard.example.com` directly to your server's public IP (DNS-only / gray cloud).
3. **Install `cert-manager` in the cluster:**
   ```bash
   kubectl apply -f https://github.com/cert-manager/cert-manager/releases/latest/download/cert-manager.yaml
   ```
4. **Create a Let's Encrypt `ClusterIssuer`** (`cluster-issuer.yaml`):
   ```yaml
   apiVersion: cert-manager.io/v1
   kind: ClusterIssuer
   metadata:
     name: letsencrypt-prod
   spec:
     acme:
       email: you@example.com
       server: https://acme-v02.api.letsencrypt.org/directory
       privateKeySecretRef:
         name: letsencrypt-prod-account-key
       solvers:
         - http01:
             ingress:
               ingressClassName: traefik
   ```
   Apply it: `kubectl apply -f cluster-issuer.yaml`.
5. **In `k8s/overlays/prod/ingress.yaml`:** uncomment the `cert-manager.io/cluster-issuer: letsencrypt-prod` annotation and skip manually creating `cloudflare-origin-tls` — `cert-manager` will automatically issue and renew the TLS certificate into the configured `secretName`.

---

### Full Cloud Teardown
```bash
cd terraform/digitalocean
terraform destroy
```
