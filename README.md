Elementrix Platform – Installation & Operations Guide
Document Version: 1.1
Audience: DevOps, Infrastructure, Security, Operations
Deployment Models: Standalone (Docker Compose) and Kubernetes

## Overview
Elementrix is a Data Hub & Marketplace platform, that leverages the concept of federated data mesh, where different teams collaborates together to provide 360 business driven data products, the products provided by the platform is discoverable, reachable, self-serviceable, available for immediate consumption by different applications / Platforms, supports economy of data , data democracy and governance of data access & distribution
Moreover, every access to any of the data products is centralized, which is subject to governance, auditing ,spike arresting and access patterns detections.

## Supported Technology Stack
| Component | Supported Versions | Notes |
| :--- | :--- | :--- |
| PostgreSQL | 14.x, 15.x, 16.x | External DB required for production |
| Kafka | 3.5+, 3.6+ | KRaft mode supported and recommended |
| Keycloak | 22.x – 26.x | Production mode with external DB |
| Elasticsearch | 8.5.x – 8.12.x | Dedicated data nodes recommended |
| Kibana | 8.5.x – 8.12.x | Must match Elasticsearch version |
| Java | 17, 21 (LTS) | Java 21 preferred |
| Docker Engine | 24.x+ | Compose v2 required |
| Kubernetes | 1.24 – 1.30 | containerd runtime recommended |


### Docker Installation (Ubuntu)

If you have not installed Docker yet, follow these steps to set up the repository and install Docker Engine on Ubuntu:

```bash
# Install Docker using the official convenience script
curl -fsSL https://get.docker.com -o get-docker.sh
sudo sh get-docker.sh
```

### Installation Troubleshooting

If you encounter `404 Not Found` or `Unable to fetch some archives` errors during installation, try updating the package list and fixing missing dependencies manually:

```bash
# Update package list again
sudo apt-get update

# Try to fix broken installs
sudo apt-get install --fix-missing
sudo apt  install docker.io docker-compose-plugin
```

#### Containerd

To install `containerd`, refer to the official documentation:
- [Containerd Installation Guide](https://github.com/containerd/containerd/blob/main/docs/getting-started.md)
- [Docker's Containerd Guide](https://docs.docker.com/engine/install/ubuntu/#install-using-the-repository) (often installed alongside Docker)

#### Podman

To install `podman`, refer to the official installation instructions:
- [Podman Installation Instructions](https://podman.io/docs/installation)

### Post-installation Steps

Manage Docker as a non-root user and verify installation:

```bash
# Add your user to the docker group
sudo usermod -aG docker $USER

# Apply the new group membership
newgrp docker

# Verify that you can run docker commands without sudo
docker ps
```

## Directory Structure

Ensure the following files and directories are present in your deployment directory:

- `services-docker-compose.yml`: Infrastructure services (Kafka, Postgres, Redis, etc.)
- `microservices-docker-compose.yml`: Application microservices.
- `monitoring-stack/`: Prometheus, Grafana, Loki and Grafana Alloy (log collector) compose file and configs.
- `elementrix-install.sh` / `elementrix-clean.sh`: install and cleanup scripts.
- `.env.example`: template for the environment variables. `elementrix-install.sh` copies it to `.env` on first run (an existing `.env` is kept).
  The host-dependent URLs (`DATA_ELEMENT_PORTAL_URL`, `API_BASE_URL`, ...) are set automatically by `elementrix-install.sh`. Update your `smtp credentials`, `allowed domains`, etc. manually.
- `etc/`: Trino configuration and catalogs (used only when the SQL Interface is enabled).
- `init.sql`: Initialization script for PostgreSQL (mapped in `services-docker-compose.yml`).
- `elementrix-realm.json`: Keycloak realm import data (mapped in `services-docker-compose.yml`).
- `nginx.conf`: Nginx configuration file for reverse proxy.
  No edits needed for the host; it only proxies to internal containers.
- `.env.frontend`: contains the web-portal settings. It is created from `.env.frontend.example` and filled in automatically by `elementrix-install.sh` (host, Keycloak URLs and realm, API port/protocol, docs URL).
- update your (`smtp credentials`, `API_BASE_URL`, `allowed domains`, etc.) in the `.env` file.
- prepare your data sources using this guide: https://docs.elementrix.io/en/debezium-guide
- after creating new data sources and application, please allow 5 minutes so all data sources and applications are fully cached.

## Deployment Steps

### 1. Registry Login

the images are hosted on a private registry (`elementrix.azurecr.io`). To get the registry credentials, please contact your sales manager.

Log in first:

```bash
docker login elementrix.azurecr.io
Username:<registry-username>
Password:<registry-password>
you must see successfully login message
```

## ▶️ Deployment Instructions

Clone the platform repository:

```bash
git clone https://github.com/elementrix-io/elementrix-io
cd elementrix-io
```

### Make the startup script executable

```bash
chmod +x elementrix-install.sh
```
## Run the platform

```bash
./elementrix-install.sh
```

Options:

| Flag | Description |
|------|-------------|
| `--host <ip-or-domain>` | Address users reach the platform on. If omitted, the script asks (default: auto-detected IP). Also settable via `ELEMENTRIX_HOST`. Rewrites the host in `.env` and `.env.frontend` (originals saved as `*.orig`) |
| `--pull` | Pull the latest images before starting |
| `--no-wait` | Do not wait for containers to become healthy (default wait: 180s, override with `WAIT_TIMEOUT=<seconds>`) |
| `-h`, `--help` | Show usage |

Please allow 5 minutes after finishing the installation script so all services can fully start.


## Mail service and allowed domain (required)

During setup the installer asks for the SMTP details (`SPRING_MAIL_HOST`, `SPRING_MAIL_PORT`, `SPRING_MAIL_USERNAME`, `SPRING_MAIL_PASSWORD`, `SPRING_MAIL_FROM`) and the `ALLOWED_DOMAIN`, and saves them to `.env`. All of them are mandatory: leaving any empty is not accepted and the setup is aborted. On a re-run, press Enter to keep the saved values. Without a terminal, the values must already be set in `.env`.

## SQL Interface (Trino + OPA)

The SQL Interface is optional and needs S3 storage (AWS S3 or compatible, such as MinIO) for the OPA policy bundle. The installer asks for the S3 details.

> **If you skip this configuration, the SQL Interface feature will be disabled and unavailable for use.** Trino and OPA are then not pulled or started.

| Installer input | Notes |
|---|---|
| Bucket name, region | Region defaults to `us-east-1` |
| Endpoint URL | Leave empty for AWS |
| Policy bundle path | Defaults to `bundle.tar.gz`; upload the bundle to the bucket |
| Access key ID, secret access key | Saved in `.env.sql` |

- **Enable later or change:** run `./elementrix-install.sh` again. With saved settings you can keep, reconfigure or skip. Skipping removes the Trino and OPA containers.
- **Without a terminal:** saved settings are used if present, otherwise the SQL Interface stays disabled.
- **Data sources:** catalogs are in `etc/catalog/`. Their values come from `.env.trino` (names listed in `.env.trino.example`); the installer asks for any that are missing.
- **Policies:** the bundle needs `allow`, `batch` and `column_mask` rules under `package trino`.
- **Demo setup:** Trino runs over HTTP on port 6443 with no login, so any username is accepted. Restrict the port to trusted addresses.

## Passwords

On a new installation the installer generates the internal passwords and saves them in `.env`. An existing installation keeps its passwords. Keycloak and Grafana start with `admin` / `admin`. If you change the Keycloak admin password, also update `KC_ADMIN_PASS` and `KYC_PASSWORD` in `.env`.

## Access Points

After successful deployment, you can access the various components at the following endpoints:

| Service | URL | Description | USERNAME | PASSWORD |
|---------|-----|-------------|----------|----------|
| **Elementrix Web Portal** | [http://your machine ip](http://localhost) | Main User Interface | sysowner@digitalforrest-me.com | 1 |
| **Keycloak** | [http://your machine ip:8080](http://localhost:8080) | Identity & Access Management | admin | admin |
| **Grafana** | [http://your machine ip:3000](http://localhost:3000) | Log viewer (Explore → Loki). No dashboards are shipped | admin | admin |
| **Prometheus** | [http://your machine ip:9090](http://localhost:9090) | Metrics |  |  |
| **Trino** (SQL Interface, if enabled) | [http://your machine ip:6443](http://localhost:6443) | SQL query engine | any | none |
| **Alloy** | [http://your machine ip:12345](http://localhost:12345) | Log collector status UI only (not for reading logs). Ships container logs to Loki |  |  |
| **Debezium Connect 1** (`connect`) | [http://your machine ip:8083](http://localhost:8083) | Debezium Kafka Connect REST API, see the [Debezium guide](https://docs.elementrix.io/en/debezium-guide) |  |  |
| **Debezium Connect 2** (`kafka-connect`) | [http://your machine ip:8084](http://localhost:8084) | Debezium Kafka Connect REST API, see the [Debezium guide](https://docs.elementrix.io/en/debezium-guide) |  |  |

> Change the default Grafana and Keycloak passwords (`admin`/`admin`) before exposing the platform outside a trusted network.


## Application Logs

Grafana is used here only as a log viewer; the platform ships no dashboards. Logs reach the end user in three steps:

1. **Alloy** (log collector) discovers every running Docker container through the Docker socket and reads its stdout/stderr. It labels each line with `container`, `image`, `compose_project`, `compose_service` and `job="docker"`.
2. Alloy pushes the lines to **Loki**, which stores them (volume `loki_data`).
3. The user reads them in **Grafana**, where Loki is already provisioned as a data source.

To view the logs of an application or service:

1. Open Grafana at `http://your machine ip:3000` and log in (`admin` / `admin` by default).
2. Go to **Explore** (compass icon in the left menu) and choose the **Loki** data source.
3. Pick a label filter, for example `container` = the service name (or `compose_service`), then click **Run query**. The same can be typed in code mode:

```
{compose_service="<service-name>"}
```

Add a text filter to search inside the logs, for example `{compose_service="<service-name>"} |= "error"`. Use the time picker (top right) to set the range and **Live** to follow new lines.

The Alloy UI (port 12345) only shows the collector's own status and pipeline health. If no logs appear, check there that the `loki.source.docker` and `loki.write` components are healthy. Logs are kept in the `loki_data` volume, so `elementrix-clean.sh --keep-data` preserves them.

## ▶️ Cleanup Instructions

### 1️⃣ Make the cleanup script executable

```bash
chmod +x elementrix-clean.sh
```

### 2️⃣ Run the cleanup

```bash
./elementrix-clean.sh
```

By default this removes the Elementrix containers, **volumes (all data)**, images and the `elementrix` network. Options:

| Flag | Description |
|------|-------------|
| `--yes` | Skip the confirmation prompt |
| `--keep-data` | Keep named volumes |
| `--keep-images` | Keep downloaded images |
| `--keep-network` | Keep the `elementrix` Docker network |

## Licensing

A valid license is required to run this platform. Elementrix enforces feature availability and expiry through cryptographically signed PEM licenses linked to each deployment's Machine ID. To obtain a license, contact us via https://elementrix.io.

### License contents

| Field | Values / Constraints |
|-------|----------------------|
| `type` | `TRIAL` or `STANDARD` |
| `productName` | Licensed product identifier (required) |
| `modules` | Non-empty subset of: `CORE`, `DATA_SQL_INTERFACE`, `REFERENCE_DATA_MANAGEMENT`, `MARKETPLACE` |
| `expirationDate` | Expiration timestamp (must be in the future) |
| `serialNumbers` | Optional list of bound hardware / machine identifiers |

The license payload does not contain per-tier user counts, API-call quotas, storage limits or overage pricing rules.

### Activating a license

1. Open **Administration → Settings → License Activation** in the portal.
2. Copy your **Machine ID** and send it to us to receive your signed `license.pem`.
3. Upload `license.pem` to activate.

Admin API endpoints (require `SETTINGS_VIEW` / `SETTINGS_MANAGE`):

| Endpoint | Purpose |
|----------|---------|
| `GET /v1/system-setting/license/machine-id` | Retrieve the deployment Machine ID |
| `POST /v1/system-setting/license/activate` | Upload and activate a signed `license.pem` (multipart file) |
| `GET /v1/system-setting/license/status` | Current activation status, type, expiry and enabled modules |

Full details: https://docs.elementrix.io/en/administration-licensing
