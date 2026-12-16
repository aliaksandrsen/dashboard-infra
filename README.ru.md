# dashboard-infra

> **Язык:** [English](README.md) | **Русский**

Переносимая инфраструктура как код (IaC) для проекта **Dashboard** (`dashboard-web` + `dashboard-server`) на **2-нодовом кластере k3s** в **Oracle Cloud Infrastructure (OCI) Always Free**, с внешней БД **Neon PostgreSQL**, внутрикластерным кэшем **Valkey** и **Traefik Ingress**.

---

## Архитектура

### Вариант 1 (по умолчанию): Traefik Ingress + Cloudflare Proxy + Origin Certificate (15 лет)

```text
Пользователь
    │
    ▼
Cloudflare (DNS + SSL + WAF + Edge-кэш статики)
    │ (порт 443 в Security List открыт ТОЛЬКО для IP Cloudflare)
    ▼
┌─────────────────────────── k3s (2 ноды) ───────────────────────────┐
│  k3s-server-1 (control-plane + Traefik Ingress)                    │
│  k3s-agent-1  (worker: dashboard-server, dashboard-web, valkey)    │
│    ├── dashboard.example.com     ──► dashboard-web (nginx, 2 pod)  │
│    └── api.dashboard.example.com ──► dashboard-server (NestJS)     │
│                                          ├──► valkey (кэш в k3s)   │
│                                          └──► Neon PostgreSQL      │
└────────────────────────────────────────────────────────────────────┘
```

### Вариант 2 (альтернатива без Cloudflare): Traefik Ingress + Let's Encrypt (`cert-manager`)

```text
Пользователь ──► [порты 80/443 открыты всем] ──► Traefik Ingress (TLS: Let's Encrypt) ──► Поды
```

### Структура репозитория

```text
dashboard-infra/
├── terraform/
│   └── oracle/           # Слой 1: OCI VCN 10.0.0.0/24, Security List, 2 VM, автогенерация inventory.ini
├── ansible/              # Слой 2: настройка Ubuntu (swap + iptables) + k3s server/agent + скачивание kubeconfig
├── k8s/                  # Слой 3: Kustomize-манифесты Kubernetes
│   ├── base/             #   общие ресурсы (dashboard-server, dashboard-web, valkey, ConfigMap)
│   └── overlays/
│       ├── local/        #   локальный 2-нодовый k3d на MacBook (Traefik Ingress на localhost:8080)
│       └── prod/         #   облако (ghcr.io образы + Ingress dashboard-prod с TLS)
└── scripts/              # local-up.sh и local-down.sh для быстрого локального запуска
```

### Где хранятся реальные IP и секреты (не попадают в Git)

Все чувствительные и окруженческие файлы исключены через [`.gitignore`](.gitignore):
- `ansible/inventory.ini` — реальные публичные/приватные IP серверов и путь к SSH-ключу (`ansible_user=ubuntu`).
- `terraform/oracle/terraform.tfvars` и `*.tfstate*` — OCID компартмента/тенанси и состояние Terraform.
- `kubeconfig.yaml` — доступ к кластеру `k3s`, который скачивает Ansible.
- `origin.pem`, `origin.key`, `k8s/**/secret.yaml`, `k8s/**/origin-tls-secret.yaml` — TLS-ключи и пароли БД.

---

## Особенности запуска `k3s` на 1 ГБ RAM (`VM.Standard.E2.1.Micro`)

При `k3s_low_memory=true` (включено по умолчанию в `ansible/inventory.example.ini` и выставляется Terraform автоматически для `VM.Standard.E2.1.Micro`):
- Ansible настраивает **2 ГБ `/swapfile`** на обеих нодах и открывает нужные порты в системном `iptables` Oracle Ubuntu (`INPUT` / `FORWARD`).
- На `k3s-server-1` отключаются необязательные модули (`--disable=local-storage --disable=metrics-server`) и ставится taint (`node-role.kubernetes.io/control-plane=true:NoSchedule`), чтобы control-plane нода держала только `k3s` + Traefik, а приложения (`dashboard-server`, `dashboard-web`, `valkey`) уезжали на `k3s-agent-1`.
- На более мощных нодах (например, ARM `VM.Standard.A1.Flex` с 6–12 ГБ RAM) поставьте `k3s_low_memory=false` в `ansible/inventory.ini`, чтобы вернуть `metrics-server`, `local-storage` и запуск подов на обеих нодах.

---

## Стратегия экономии Neon Free Tier и настройка Kubernetes Probes

Рекомендуемые настройки проекта Neon (`<your-neon-project-id>`, Postgres 18):
- **Compute size:** фиксированные **`0.25 CU`** (`autoscaling_limit_min_cu = 0.25`, `autoscaling_limit_max_cu = 0.25`) — на бесплатном тарифе (100 CU-hours/мес) это даёт **400 активных часов в месяц** вместо 50 часов при разгоне до 2 CU.
- **Scale-to-zero:** `suspend_timeout_seconds = 0` (значение по умолчанию для Free — база засыпает через **5 минут** простоя).
- **History retention:** `history_retention_seconds = 0` (история для Instant Restore отключена, чтобы не расходовать лимит хранилища).

### Почему пробы K8s настроены нестандартно (`startupProbe` vs `readinessProbe`)

В `dashboard-server` есть два health-эндпоинта (`src/health/health.controller.ts`):
- `GET /health/ready` — делает реальный `pingCheck` в **Neon PostgreSQL** и **Valkey**.
- `GET /health/live` — отвечает `{ status: "ok" }` из памяти **без обращения к БД**.

В стандартной схеме Kubernetes `readinessProbe` стучится в `/health/ready` каждые 10 секунд. Для Neon Free Tier это проблема: каждые 10 секунд сбрасывается 5-минутный таймер простоя, **база не засыпает никогда** и сжигает 400 часов за ~16.6 дней даже при нулевом трафике.

Поэтому в [`k8s/base/dashboard-server.yaml`](k8s/base/dashboard-server.yaml) используется схема:

| Проба | Эндпоинт | Как работает | Зачем |
|---|---|---|---|
| `startupProbe` | `/health/ready` | Срабатывает **только при старте** нового пода (`periodSeconds: 5`, `failureThreshold: 18`), затем отключается навсегда | Гарантирует при деплое, что под действительно видит Neon и Valkey |
| `readinessProbe` | `/health/live` | Каждые 10 сек проверяет процесс NestJS **без запросов в Neon** | Не будит базу и даёт ей засыпать через 5 минут простоя |
| `livenessProbe` | `/health/live` | Каждые 20 сек проверяет, что Node.js не завис | Перезапускает зависший под без пробуждения БД |

### Разделение `DATABASE_URL` и `DATABASE_URL_UNPOOLED`

Neon даёт две строки подключения:
- **`DATABASE_URL`** (с суффиксом `-pooler`, через PgBouncer в режиме `transaction`) — используется основным контейнером `dashboard-server` для обычных HTTP-запросов.
- **`DATABASE_URL_UNPOOLED`** (прямое подключение, без `-pooler`) — используется только в `initContainer` (`prisma-migrate`) для безопасного выполнения `prisma migrate deploy`.

---

## Важное ограничение при масштабировании `dashboard-server`

Сейчас `replicas: 1` в [`k8s/base/dashboard-server.yaml`](k8s/base/dashboard-server.yaml).
Внутри `dashboard-server` работает встроенный `@nestjs/schedule` cron (`STRIPE_SYNC_CRON`, по умолчанию раз в сутки в `00:05 America/New_York`). Если увеличить `replicas > 1`, эта задача будет выполняться одновременно на каждой реплике. Перед масштабированием API на 2+ реплики нужно либо добавить распределённый lock через Valkey, либо вынести синхронизацию в отдельный Kubernetes `CronJob`.

---

## Быстрый старт локально на MacBook (`k3d` = 2-нодовый `k3s`)

Предусловия: `docker`, `kubectl`, `k3d`, а также заполненный файл `../dashboard-server/.env` (с `DATABASE_URL` и `DATABASE_URL_UNPOOLED` от Neon).

```bash
./scripts/local-up.sh
```

Проверка:
- Фронтенд в браузере: `http://localhost:8080`
- API live: `http://api.localhost:8080/health/live`
- API ready: `http://api.localhost:8080/health/ready`

Удаление локального кластера:
```bash
./scripts/local-down.sh
```

---

## Репетиция Ansible на локальных Ubuntu VM (`Multipass`) — опционально

```bash
brew install --cask multipass
multipass launch 24.04 --name k3s-node-1 --cpus 2 --memory 2G --disk 15G
multipass launch 24.04 --name k3s-node-2 --cpus 2 --memory 2G --disk 15G
multipass list   # посмотреть локальные IP
```
Пропишите свой публичный SSH-ключ в `~/.ssh/authorized_keys` внутри обеих VM, скопируйте `ansible/inventory.example.ini` в `ansible/inventory.ini` с этими IP и пользователем `ubuntu`, после чего запустите `ansible-playbook -i inventory.ini site.yml`.

---

## Деплой в Oracle Cloud и переезд на новый кластер

### 1. Слой 1 — VCN, Security List и 2 VM (`Terraform` или вручную в консоли)

**Через Terraform (требует `~/.oci/config`):**
```bash
cd terraform/oracle
cp terraform.tfvars.example terraform.tfvars
# Заполните compartment_ocid, availability_domain и пути к SSH-ключам
terraform init
terraform apply
```
Terraform автоматически сгенерирует `ansible/inventory.ini` с публичными и приватными IP обоих серверов.

**Или если создали 2 инстанса вручную в консоли Oracle Cloud:**
1. Скопируйте `ansible/inventory.example.ini` в `ansible/inventory.ini` и впишите реальные IP и путь к SSH-ключу.
2. В консоли Oracle (`Networking → Virtual Cloud Networks → <ваша VCN> → Security Lists → Default Security List`) добавьте 3 правила **Ingress Rules**:
   - `Source CIDR: 10.0.0.0/24`, `IP Protocol: All Protocols` (связь между нодами внутри VCN)
   - `Source CIDR: 0.0.0.0/0` (или `ВАШ_IP/32`), `IP Protocol: TCP`, `Port: 6443` (доступ `kubectl`)
   - `Source CIDR: 0.0.0.0/0` (или IP Cloudflare), `IP Protocol: TCP`, `Port: 443` (HTTPS-трафик в Traefik)

### 2. Слой 2 — Установка `k3s` на обе ноды (`Ansible`)
```bash
cd ansible
ansible-playbook -i inventory.ini site.yml
```
Ansible настроит 2 ГБ swap, откроет порты в `iptables` Oracle Ubuntu, установит `k3s server` + `k3s agent` и скачает `kubeconfig.yaml` в корень `dashboard-infra`.

Проверка:
```bash
export KUBECONFIG="$(pwd)/../kubeconfig.yaml"
kubectl get nodes
```

### 3. Слой 3 — Раскатить приложение (Вариант 1: Cloudflare Proxy + Origin Certificate)

1. В `k8s/overlays/prod/ingress.yaml` и `k8s/overlays/prod/kustomization.yaml` замените плейсхолдеры доменов `dashboard.example.com` / `api.dashboard.example.com` (и при необходимости `ghcr.io/...`).
2. В панели Cloudflare (`SSL/TLS → Origin Server`) выпустите **15-летний Origin Certificate**, сохраните его локально в `origin.pem` и `origin.key` (файлы `*.pem` и `*.key` в `.gitignore`).
3. Включите в Cloudflare режим **`SSL/TLS → Overview → Full (Strict)`**.
4. В Cloudflare DNS добавьте две `A`-записи с включённым проксированием (оранжевое облачко) на публичный IP `k3s-server-1`:
   - `dashboard` → `<k3s_server_public_ip>`
   - `api.dashboard` → `<k3s_server_public_ip>`
5. Создайте секреты и примените манифесты:

```bash
kubectl apply -f k8s/base/namespace.yaml

# Секрет приложения (Neon + Stripe)
kubectl -n dashboard create secret generic dashboard-server-secret \
  --from-literal=DATABASE_URL='...' \
  --from-literal=DATABASE_URL_UNPOOLED='...' \
  --from-literal=STRIPE_SECRET_KEY='...'

# 15-летний Cloudflare Origin Certificate для Traefik Ingress
kubectl -n dashboard create secret tls cloudflare-origin-tls \
  --cert=origin.pem \
  --key=origin.key

# Деплой кластера
kubectl apply -k k8s/overlays/prod
```

6. *(Рекомендуется)* Закройте порт `443` на нодах от всего интернета, оставив доступ только для IP Cloudflare (по умолчанию в `ansible/inventory.ini` уже стоит `cloudflare_only_https=true`):
   ```bash
   cd ansible
   ansible-playbook -i inventory.ini site.yml --tags cloudflare-firewall
   ```

---

### Вариант 2 (альтернатива без Cloudflare): Traefik Ingress + Let's Encrypt (`cert-manager`)

Используйте этот вариант, если нужна полная независимость от прокси Cloudflare (или если основная аудитория находится в регионах с нестабильной работой Cloudflare):

1. **Firewall (`terraform/oracle/main.tf` / OCI Security List + Ansible):** откройте порты `80` (нужен для HTTP-01 проверки Let's Encrypt) и `443` для `0.0.0.0/0`. Если ранее был включён фильтр только под Cloudflare, поменяйте в `ansible/inventory.ini` на `cloudflare_only_https=false` и перенакатите:
   ```bash
   cd ansible && ansible-playbook -i inventory.ini site.yml --tags cloudflare-firewall
   ```
2. **DNS:** направьте `A`-записи `dashboard.example.com` и `api.dashboard.example.com` напрямую на публичный IP `k3s-server-1` (без проксирования / серое облачко).
3. **Установите `cert-manager` в кластер:**
   ```bash
   kubectl apply -f https://github.com/cert-manager/cert-manager/releases/latest/download/cert-manager.yaml
   ```
4. **Создайте `ClusterIssuer` для Let's Encrypt** (`cluster-issuer.yaml`):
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
   Примените: `kubectl apply -f cluster-issuer.yaml`.
5. **В `k8s/overlays/prod/ingress.yaml`:** раскомментируйте аннотацию `cert-manager.io/cluster-issuer: letsencrypt-prod` и уберите ручное создание `cloudflare-origin-tls` — `cert-manager` сам выпустит и будет продлевать TLS-сертификат автоматически.

---

### Полное удаление инфраструктуры (если создавалась через Terraform)
```bash
cd terraform/oracle
terraform destroy
```
