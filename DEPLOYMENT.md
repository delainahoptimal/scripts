# Ubuntu VPS deployment

This deployment targets the current Django/PostGIS backend and Next.js frontend.
It creates independent `staging` and `production` Linux service accounts,
PostgreSQL databases, Redis logical databases, application ports, systemd
services, Nginx virtual hosts, HTTPS certificates, and daily local database
backups. It does not expose PostgreSQL or Redis to the public network.

## Before bootstrapping

1. Use a supported Ubuntu LTS release with at least the requested 4 vCPU / 16 GB
   RAM.
2. Point four different DNS names at the VPS public IP: one frontend and one API
   hostname for each environment. Ensure inbound TCP ports 80 and 443 are
   allowed by both the VPS firewall and provider firewall. Keep SSH access
   allowed; this script does not change firewall rules. For a local test, use a
   disposable Ubuntu VM and `.test` hostnames mapped to the VM instead.
3. Check out or copy the project source onto the VPS. Run the script from that
   checkout as root using `sudo`; the script installs Node.js 22 from the
   NodeSource signed APT repository.
4. Ensure the source includes the current `backend/.env.example`,
   `frontend/package-lock.json`, and this script.

## Bootstrap once

```bash
sudo ./scripts/deploy.sh bootstrap \
  staging.delainah.com stagingapi.delainah.com \
  www.delainah.com api.delainah.com \
  ops@delainah.com
```

Bootstrap installs Python/build and GIS libraries, PostgreSQL with PostGIS,
Redis, Nginx, Certbot, and Node.js. It creates:

- Linux users `staging` and `production` (non-login service accounts).
- Databases `delainah_staging` and `delainah_production`, each owned by its
  matching least-privilege database role.
- Separate backend/frontend services, ports, Celery worker/beat services, and
  Redis logical databases for each environment.
- HTTPS certificates covering each environment's frontend and API hostnames.
  DNS and ports 80/443 must be ready before running bootstrap; Certbot will
  stop with an error if validation fails.
- A daily PostgreSQL custom-format dump under `/var/backups/delainah`, retained
  locally for 14 days.

Bootstrap preserves existing application `.env` files and secrets on reruns.
New backend environment files are private to their service user and get unique
Django, database, KYC-encryption, and payout-encryption keys.
If bootstrap stops with an error, resolve the reported issue and rerun the same
bootstrap command; existing service accounts, databases, and environment files
are reused.

## Local test in a disposable VM

`bootstrap --local-test` performs the same host and database setup but creates
self-signed certificates and skips Let's Encrypt validation. Deploy the app
afterward using the normal `deploy staging` and `deploy production` commands.
Bootstrap still installs packages, creates users/databases, and writes
system-wide Nginx and systemd configuration, so run it only inside a disposable
Ubuntu VM or a throwaway server snapshot—not on your daily workstation or
production VPS.

Map these names to the VM's reachable IP in the **client machine's** hosts file
(or configure equivalent local DNS):

```text
<VM-IP> staging.delainah.test stagingapi.delainah.test
<VM-IP> www.delainah.test api.delainah.test
```

Then run inside the VM:

```bash
sudo ./scripts/deploy.sh bootstrap --local-test \
  staging.delainah.test stagingapi.delainah.test \
  www.delainah.test api.delainah.test
sudo ./scripts/deploy.sh deploy staging
sudo ./scripts/deploy.sh deploy production
```

Use `curl -k` for local HTTPS checks because the generated certificates are
self-signed, for example:

```bash
curl -kI https://staging.delainah.test
curl -kI https://stagingapi.delainah.test/admin/login/
```

Browsers will show a certificate warning unless you explicitly trust the local
certificate. Never use `--local-test` with the real `delainah.com` hostnames or
with real production data.

## Deploy each environment

Run these commands from the same project checkout after bootstrap:

```bash
sudo ./scripts/deploy.sh deploy staging
sudo ./scripts/deploy.sh deploy production
```

Each deploy syncs the current checkout to that environment, installs locked
frontend dependencies (including build-time dev dependencies) and backend
requirements, builds Next.js, checks Django, applies migrations, seeds baseline
RBAC/document types, collects static files, restarts its systemd services, and
checks that the frontend responds locally.
To publish a change, update the checkout and rerun `deploy` for the intended
environment. Deploy staging and test it before deploying production.

The frontend is available at `https://staging.delainah.com` and
`https://www.delainah.com`. The direct API origins are
`https://stagingapi.delainah.com/api/v1` and
`https://api.delainah.com/api/v1`. Nginx routes the API hostname directly to
Django; the frontend's server-side API proxy continues to use its isolated
loopback backend port.

## Complete environment-specific configuration

The project intentionally does not contain credentials for external vendors.
Configure real provider settings separately in each service's backend file:

```bash
sudo -u staging nano /srv/delainah/staging/backend/.env
sudo -u production nano /srv/delainah/production/backend/.env
```

Set the required credentials and production callback/from-address values for
the services you enable: Resend email, BulkSMS Nigeria, Paystack, Cloudflare R2,
and optional advisory AI. Keep SMS sandbox mode enabled until live SMS delivery
is intentionally enabled and tested. Never copy production credentials or data
into staging. After editing a backend environment file, restart only that
environment's backend and Celery services:

```bash
sudo systemctl restart delainah-staging-backend delainah-staging-celery-worker delainah-staging-celery-beat
sudo systemctl restart delainah-production-backend delainah-production-celery-worker delainah-production-celery-beat
```

The frontend API proxy variables are managed in
`/etc/delainah/staging-frontend.env` and
`/etc/delainah/production-frontend.env`; do not point staging at the production
backend.

## Operations

```bash
sudo ./scripts/deploy.sh status
sudo journalctl -u delainah-staging-backend -u delainah-staging-frontend -f
sudo journalctl -u delainah-production-celery-worker -u delainah-production-celery-beat -f
sudo systemctl list-timers delainah-db-backup.timer
```

Backups on the same VPS are useful for recovery from application errors but are
not disaster recovery. Configure and test encrypted off-site PostgreSQL backups
before accepting production data. A custom-format dump can be restored with
`pg_restore`; take a separate backup before any manual restore or destructive
database operation. Do not point both environments at the same database.

The script deliberately does not create an administrator account, configure
vendor accounts, migrate data from the development SQLite database, or alter
firewall rules. Create the first administrator separately in each environment:

```bash
sudo -u staging /srv/delainah/staging/backend/.venv/bin/python \
  /srv/delainah/staging/backend/manage.py createsuperuser
sudo -u production /srv/delainah/production/backend/.venv/bin/python \
  /srv/delainah/production/backend/manage.py createsuperuser
```

Handle any initial data migration as a separately backed-up operation.
