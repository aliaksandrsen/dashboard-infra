# dashboard-infra

> **Язык:** [English](README.md) | **Русский**

Переносимая инфраструктура как код (IaC) для проекта **Dashboard** (`dashboard-web` + `dashboard-server`) на **2-нодовом кластере k3s**, с внешней БД **Neon PostgreSQL**, внутрикластерным кэшем **Valkey** и классическим **Traefik Ingress**.

---

## Архитектура

### Вариант 1 (по умолчанию): Traefik Ingress + Cloudflare Proxy + Origin Certificate (15 лет)

```text
Пользователь
    │
    ▼
Cloudflare (DNS + SSL + WAF + Edge-кэш статики)
    │ (порт 443 в Firewall открыт ТОЛЬКО для IP Cloudflare)
    ▼
┌─────────────────────────── k3s (2 ноды) ───────────────────────────┐
│  Traefik Ingress (встроен в k3s, TLS: Cloudflare Origin Cert)      │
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
│   └── digitalocean/     # Слой 1: 2 VPS, VPC 10.10.0.0/24, Firewall, автогенерация inventory.ini
├── ansible/              # Слой 2: настройка Ubuntu + установка k3s server/agent + скачивание kubeconfig
├── k8s/                  # Слой 3: Kustomize-манифесты Kubernetes
│   ├── base/             #   общие ресурсы (dashboard-server, dashboard-web, valkey, ConfigMap)
│   └── overlays/
│       ├── local/        #   локальный 2-нодовый k3d на MacBook (Traefik Ingress на localhost:8080)
│       └── prod/         #   облако (ghcr.io образы + Ingress dashboard-prod с TLS)
└── scripts/              # local-up.sh и local-down.sh для быстрого локального запуска
```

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
- **`DATABASE_URL_UNPOOLED`** (прямое подключение, без `-pooler`) — используется только в `initContainer` (`prisma-migrate`) для безопасного выполнения `prisma migrate deploy` (так как Prisma Migrate использует сессионные блокировки/prepared statements).

---

## Важное ограничение при масштабировании `dashboard-server`

Сейчас `replicas: 1` в [`k8s/base/dashboard-server.yaml`](k8s/base/dashboard-server.yaml).
Внутри `dashboard-server` работает встроенный `@nestjs/schedule` cron (`STRIPE_SYNC_CRON`, по умолчанию раз в сутки в `00:05 America/New_York`). Если увеличить `replicas > 1`, эта задача будет выполняться одновременно на каждой реплике. Перед масштабированием API на 2+ реплики нужно либо добавить распределённый lock через Valkey, либо вынести синхронизацию в отдельный Kubernetes `CronJob`.

*(При этом `dashboard-web` уже работает в `replicas: 2` с `podAntiAffinity`, распределяясь по обеим нодам кластера.)*

---

## Быстрый старт локально на MacBook (`k3d` = 2-нодовый `k3s`)

Предусловия: `docker`, `kubectl`, `k3d`, а также заполненный файл `../dashboard-server/.env` (с `DATABASE_URL` и `DATABASE_URL_UNPOOLED` от Neon).

```bash
./scripts/local-up.sh
```

Скрипт:
1. Создаст 2-нодовый кластер `k3d` с именем `dashboard` (`1 server + 1 agent`) и пробросит порт `8080`.
2. Соберёт Docker-образы `dashboard-server:local` и `dashboard-web:local` (`VITE_API_URL=http://api.localhost:8080`).
3. Импортирует оба образа в `k3d`.
4. Безопасно создаст Secret `dashboard-server-secret` из `../dashboard-server/.env` (без вывода значений).
5. Накатит `kubectl apply -k k8s/overlays/local` и дождётся готовности всех подов.

Проверка:
- Фронтенд в браузере: `http://localhost:8080`
- API live: `http://api.localhost:8080/health/live`
- API ready: `http://api.localhost:8080/health/ready`
- Состояние кластера:
  ```bash
  kubectl get nodes
  kubectl get pods -n dashboard -o wide
  ```

Удаление локального кластера:
```bash
./scripts/local-down.sh
```

---

## Репетиция Ansible на локальных Ubuntu VM (`Multipass`) — опционально

Если хочется до покупки облачных VPS отрепетировать именно работу **Ansible** на «чистых» Ubuntu-серверах (без VirtualBox, который плохо работает на Apple Silicon):

```bash
brew install --cask multipass
multipass launch 24.04 --name k3s-node-1 --cpus 2 --memory 2G --disk 15G
multipass launch 24.04 --name k3s-node-2 --cpus 2 --memory 2G --disk 15G
multipass list   # посмотреть локальные IP
```
Пропишите свой публичный SSH-ключ в `~/.ssh/authorized_keys` внутри обеих VM, скопируйте `ansible/inventory.example.ini` в `ansible/inventory.ini` с этими IP и пользователем `ubuntu`, после чего прогоните:
```bash
cd ansible
ansible-playbook -i inventory.ini site.yml
```

---

## Раскатка в облако и быстрый переезд между аккаунтами DigitalOcean

Весь переезд на новый аккаунт DigitalOcean (или новый кластер) занимает 5–10 минут:

### 1. Слой 1 — Создать 2 VPS, VPC и Firewall (`Terraform`)
```bash
cd terraform/digitalocean
cp terraform.tfvars.example terraform.tfvars
# Впишите в terraform.tfvars новый do_token (или export TF_VAR_do_token="...")
terraform init
terraform apply
```
Terraform автоматически создаст `ansible/inventory.ini` с публичными и приватными IP обоих дроплетов.

### 2. Слой 2 — Установить `k3s` на обе ноды (`Ansible`)
```bash
cd ../../ansible
ansible-playbook -i inventory.ini site.yml
```
Ansible установит `k3s server` (со встроенным Traefik Ingress), подключит `k3s agent` по приватной VPC-сети `10.10.0.0/24` и скачает готовый `kubeconfig.yaml` в корень `dashboard-infra`.

Проверка:
```bash
export KUBECONFIG="$(pwd)/../kubeconfig.yaml"
kubectl get nodes
```

### 3. Слой 3 — Раскатить приложение (Вариант 1: Cloudflare Proxy + Origin Certificate)

1. В `k8s/overlays/prod/ingress.yaml` и `k8s/overlays/prod/kustomization.yaml` замените плейсхолдеры доменов `dashboard.example.com` / `api.dashboard.example.com` (и при необходимости `ghcr.io/...`).
2. В панели Cloudflare (`SSL/TLS → Origin Server`) выпустите **15-летний Origin Certificate**, сохраните его локально в `origin.pem` и `origin.key` (файлы `*.pem` и `*.key` в `.gitignore`).
3. Включите в Cloudflare режим **`SSL/TLS → Overview → Full (Strict)`**.
4. В Cloudflare DNS добавьте две `A`-записи с включённым проксированием (оранжевое облачко) на публичный IP сервера (`k3s_server_public_ip` из `terraform output`):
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

---

### Вариант 2 (альтернатива без Cloudflare): Traefik Ingress + Let's Encrypt (`cert-manager`)

Используйте этот вариант, если нужна полная независимость от прокси Cloudflare (или если основная аудитория находится в регионах с нестабильной работой Cloudflare):

1. **Terraform Firewall (`terraform/digitalocean/main.tf`):** откройте порты `80` (нужен для HTTP-01 проверки Let's Encrypt) и `443` для всего интернета `["0.0.0.0/0", "::/0"]` вместо `local.cloudflare_ips`.
2. **DNS:** направьте `A`-записи `dashboard.example.com` и `api.dashboard.example.com` напрямую на публичный IP сервера (без проксирования / серое облачко).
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
5. **В `k8s/overlays/prod/ingress.yaml`:** раскомментируйте аннотацию `cert-manager.io/cluster-issuer: letsencrypt-prod` и уберите ручное создание `cloudflare-origin-tls` — `cert-manager` сам выпустит и будет продлевать TLS-сертификат в указанный `secretName`.

---

### Полное удаление облачной инфраструктуры
```bash
cd terraform/digitalocean
terraform destroy
```
