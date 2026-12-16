# dashboard-infra

> **Language:** **English** | [Русский](README.ru.md)

Portable Infrastructure as Code (IaC) for the **Dashboard** project (`dashboard-web` + `dashboard-server`) running on a **2-node k3s cluster** on **Oracle Cloud Infrastructure (OCI) Always Free**, using an external **Neon PostgreSQL** database, an in-cluster **Valkey** cache, and **Traefik Ingress**.

---

## Architecture

### Option 1 (Default): Traefik Ingress + Cloudflare Proxy + Origin Certificate (15 years)

```text
User
  │
  ▼
Cloudflare (DNS + SSL + WAF + Edge Static Caching)
  │ (OCI Security List port 443 open ONLY to Cloudflare IPs)
  ▼
┌─────────────────────────── k3s (2 nodes) ──────────────────────────┐
│  k3s-server-1 (control-plane + Traefik Ingress)                    │
│  k3s-agent-1  (worker: dashboard-server, dashboard-web, valkey)    │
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
│   └── oracle/           # Layer 1: OCI VCN 10.0.0.0/24, Security List, 2 VMs, auto-generated inventory.ini
├── ansible/              # Layer 2: Ubuntu setup (swap + iptables) + k3s server/agent + kubeconfig fetch
├── k8s/                  # Layer 3: Kubernetes Kustomize manifests
│   ├── base/             #   shared resources (dashboard-server, dashboard-web, valkey, ConfigMap)
│   └── overlays/
│       ├── local/        #   local 2-node k3d cluster on macOS (Traefik Ingress on localhost:8080)
│       └── prod/         #   production (ghcr.io images + dashboard-prod Ingress with TLS)
└── scripts/              # local-up.sh and local-down.sh for quick local startup
```

### Where Real IPs & Secrets Live (Never Committed to Git)

All sensitive or environment-specific files are excluded via [`.gitignore`](.gitignore):
- `ansible/inventory.ini` — real public/private IPs and SSH key path (`ansible_user=ubuntu`).
- `terraform/oracle/terraform.tfvars` and `*.tfstate*` — OCI compartment/tenancy OCIDs and state.
- `kubeconfig.yaml` — cluster admin credentials fetched by Ansible.
- `origin.pem`, `origin.key`, `k8s/**/secret.yaml`, `k8s/**/origin-tls-secret.yaml` — TLS keys and database secrets.

---

## Running `k3s` on 1 GB RAM Nodes (`VM.Standard.E2.1.Micro`)

When `k3s_low_memory=true` (enabled by default in `ansible/inventory.example.ini` and automatically set by Terraform for `VM.Standard.E2.1.Micro`):
- Ansible configures a **2 GB `/swapfile`** on both nodes and opens required ports in Oracle Ubuntu's default `iptables` (`INPUT` / `FORWARD`).
- `k3s-server-1` disables non-essential storage/metrics addons (`--disable=local-storage --disable=metrics-server`) and sets a control-plane taint (`node-role.kubernetes.io/control-plane=true:NoSchedule`), keeping `k3s` + Traefik isolated on node 1 while `dashboard-server`, `dashboard-web`, and `valkey` run on `k3s-agent-1`.
- For larger nodes (e.g. ARM `VM.Standard.A1.Flex` with 6–12 GB RAM), set `k3s_low_memory=false` in `ansible/inventory.ini` to keep `metrics-server`, `local-storage`, and multi-node pod scheduling enabled.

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

In a standard Kubernetes setup, `readinessProbe` hits `/health/ready` every 10 seconds. With Neon Free Tier that resets the 5-minute idle timer continuously, **preventing the database from ever sleeping** and burning all 400 hours in ~16.6 days even with zero traffic.

To avoid this, [`k8s/base/dashboard-server.yaml`](k8s/base/dashboard-server.yaml) splits the probes:

| Probe | Endpoint | Behavior | Purpose |
|---|---|---|---|
| `startupProbe` | `/health/ready` | Runs **only at pod startup** (`periodSeconds: 5`, `failureThreshold: 18`), then stops permanently | Ensures on deploy that the pod can actually reach Neon and Valkey |
| `readinessProbe` | `/health/live` | Checks the NestJS process every 10s **without querying Neon** | Lets Neon suspend after 5 minutes of inactivity |
| `livenessProbe` | `/health/live` | Checks every 20s that Node.js is responsive | Restarts a stuck pod without waking the database |

### Splitting `DATABASE_URL` and `DATABASE_URL_UNPOOLED`

Neon provides two connection strings:
- **`DATABASE_URL`** (with `-pooler` suffix, routed through PgBouncer in `transaction` mode) — used by the main `dashboard-server` container for normal HTTP traffic.
- **`DATABASE_URL_UNPOOLED`** (direct connection, without `-pooler`) — used only by the `prisma-migrate` `initContainer` to safely run `prisma migrate deploy`.

---

## Scaling Caveat for `dashboard-server`

Currently `replicas: 1` in [`k8s/base/dashboard-server.yaml`](k8s/base/dashboard-server.yaml).
`dashboard-server` runs an embedded `@nestjs/schedule` cron job (`STRIPE_SYNC_CRON`, daily at `00:05 America/New_York` by default). Increasing `replicas > 1` will execute that job simultaneously on every replica. Before scaling the API to 2+ replicas, either add a distributed lock via Valkey or extract the sync task into a Kubernetes `CronJob`.

---

## Local Quickstart on macOS (`k3d` = 2-node `k3s`)

Prerequisites: `docker`, `kubectl`, `k3d`, and a populated `../dashboard-server/.env` file (containing Neon `DATABASE_URL` and `DATABASE_URL_UNPOOLED`).

```bash
./scripts/local-up.sh
```

Verification:
- Frontend in browser: `http://localhost:8080`
- API live: `http://api.localhost:8080/health/live`
- API ready: `http://api.localhost:8080/health/ready`

Tear down the local cluster:
```bash
./scripts/local-down.sh
```

---

## Rehearsing Ansible on Local Ubuntu VMs (`Multipass`) — Optional

```bash
brew install --cask multipass
multipass launch 24.04 --name k3s-node-1 --cpus 2 --memory 2G --disk 15G
multipass launch 24.04 --name k3s-node-2 --cpus 2 --memory 2G --disk 15G
multipass list   # check local IPs
```
Inject your public SSH key into `~/.ssh/authorized_keys` inside both VMs, copy `ansible/inventory.example.ini` to `ansible/inventory.ini` with those IPs and `ansible_user=ubuntu`, then run `ansible-playbook -i inventory.ini site.yml`.

---

## Oracle Cloud Deployment & Re-provisioning

### 1. Layer 1 — Provision VCN, Security List & 2 VMs (`Terraform` or Manual Console)

**Via Terraform (requires `~/.oci/config`):**
```bash
cd terraform/oracle
cp terraform.tfvars.example terraform.tfvars
# Fill in compartment_ocid, availability_domain, and SSH key paths
terraform init
terraform apply
```
Terraform automatically writes `ansible/inventory.ini` with both nodes' public and private IPs.

**Or if you created the 2 instances manually in the Oracle Cloud Console:**
1. Copy `ansible/inventory.example.ini` to `ansible/inventory.ini` and fill in your two nodes' public/private IPs and SSH key.
2. In Oracle Cloud Console (`Networking → Virtual Cloud Networks → <your-vcn> → Security Lists → Default Security List`), add these **Ingress Rules**:
   - `Source CIDR: 10.0.0.0/24`, `IP Protocol: All Protocols` (intra-VCN node traffic)
   - `Source CIDR: 0.0.0.0/0` (or `YOUR_IP/32`), `IP Protocol: TCP`, `Port: 6443` (`kubectl` API)
   - `Source CIDR: 0.0.0.0/0` (or Cloudflare IPs), `IP Protocol: TCP`, `Port: 443` (Traefik HTTPS)

### 2. Layer 2 — Install `k3s` on Both Nodes (`Ansible`)
```bash
cd ansible
ansible-playbook -i inventory.ini site.yml
```
Ansible configures swap, updates `iptables` on Oracle Ubuntu, installs `k3s server` + `k3s agent`, and downloads `kubeconfig.yaml` to the root of `dashboard-infra`.

Verify:
```bash
export KUBECONFIG="$(pwd)/../kubeconfig.yaml"
kubectl get nodes
```

### 3. Layer 3 — Deploy the Application (Option 1: Cloudflare Proxy + Origin Certificate)

1. Update domain placeholders `dashboard.example.com` / `api.dashboard.example.com` (and `ghcr.io/...` images if needed) in `k8s/overlays/prod/ingress.yaml` and `k8s/overlays/prod/kustomization.yaml`.
2. In the Cloudflare dashboard (`SSL/TLS → Origin Server`), generate a **15-year Origin Certificate** and save it locally as `origin.pem` and `origin.key` (`*.pem` and `*.key` are ignored in `.gitignore`).
3. Set Cloudflare **`SSL/TLS → Overview → Full (Strict)`**.
4. In Cloudflare DNS, add two proxied `A` records (orange cloud enabled) pointing to `k3s-server-1` public IP:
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

6. *(Recommended)* Restrict port `443` on the nodes strictly to Cloudflare IP ranges (enabled by default with `cloudflare_only_https=true` in `ansible/inventory.ini`):
   ```bash
   cd ansible
   ansible-playbook -i inventory.ini site.yml --tags cloudflare-firewall
   ```

---

### Option 2 (Alternative without Cloudflare): Traefik Ingress + Let's Encrypt (`cert-manager`)

Use this option if you want zero dependency on Cloudflare Proxy (or if your audience is in regions with restricted Cloudflare connectivity):

1. **Firewall (`terraform/oracle/main.tf` / OCI Security List + Ansible):** open ports `80` (required for Let's Encrypt HTTP-01 challenge) and `443` to `0.0.0.0/0`. If you previously enabled the Cloudflare-only firewall, set `cloudflare_only_https=false` in `ansible/inventory.ini` and re-run:
   ```bash
   cd ansible && ansible-playbook -i inventory.ini site.yml --tags cloudflare-firewall
   ```
2. **DNS:** point `A` records for `dashboard.example.com` and `api.dashboard.example.com` directly to `k3s-server-1` public IP (DNS-only / gray cloud).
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
5. **In `k8s/overlays/prod/ingress.yaml`:** uncomment `cert-manager.io/cluster-issuer: letsencrypt-prod` and skip manually creating `cloudflare-origin-tls` — `cert-manager` will issue and renew the TLS certificate automatically.

---

### Full Cloud Teardown (if provisioned via Terraform)
```bash
cd terraform/oracle
terraform destroy
```
