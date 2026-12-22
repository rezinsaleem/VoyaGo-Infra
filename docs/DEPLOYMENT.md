# Deploying VoyaGo

This guide puts the whole stack on **one Linux host** with Docker Compose, behind
[Caddy](https://caddyserver.com) for automatic HTTPS. It is the simplest setup that is still
secure, and it is enough for a demo or a small production load. At the end there are notes on
moving pieces to managed services when you outgrow one machine.

```mermaid
flowchart LR
  U["Browser"] -- "HTTPS :443" --> C["Caddy<br/>TLS, routing"]
  C -- "/api, /socket.io, /docs" --> GW["API Gateway"]
  C -- "everything else" --> WEB["Client (nginx)"]
  GW --> S["User · Auth · Ride · Chat<br/>(gRPC, internal network)"]
  S --> DB[("MongoDB · Redis<br/>(internal network)")]
```

Only ports 80 and 443 are exposed. The gateway, services, MongoDB and Redis are reachable
only on the Compose network.

## 1. What you need

| Item | Notes |
| --- | --- |
| A Linux VM | 2 vCPU / 4 GB RAM is comfortable (all 7 containers plus MongoDB). Any provider: Hetzner, DigitalOcean, Lightsail, EC2, GCE. |
| A domain | An `A` (and `AAAA` if you have IPv6) record pointing at the VM, e.g. `voyago.example.com`. |
| Docker | Docker Engine with Compose **v2.24 or newer** (`docker compose version`); the override uses `!reset`. |
| SMTP account | Required in production: OTP and booking emails are sent for real. A Gmail app password works (the services use Gmail's SMTP). |
| Optional keys | Google Maps and OAuth (places search, Google sign-in), Razorpay (payments), AWS S3 (profile photos, ID documents). Without them the related feature reports that it isn't configured; the rest works. |

Open only **22, 80 and 443** in the VM's firewall or security group.

## 2. Get the code

The Compose file builds every service from its repository, so clone them side by side:

```bash
mkdir voyago && cd voyago
for repo in Infra ApiGateway Auth-Service User-Service Ride-Service Chat-Service Client; do
  git clone https://github.com/rezinsaleem/VoyaGo-$repo.git
done
cd VoyaGo-Infra
```

## 3. Configure

```bash
cp .env.example .env
```

Set at least these in `.env`:

| Variable | Value |
| --- | --- |
| `DOMAIN` | Your domain, e.g. `voyago.example.com` (add this line; it is only used in production). |
| `JWT_ACCESS_SECRET`, `JWT_REFRESH_SECRET` | Two **different** random values: `openssl rand -base64 48` |
| `ADMIN_EMAIL`, `ADMIN_PASSWORD` | Admin panel login. Use a long, unique password. |
| `SMTP_USER`, `SMTP_PASS` | Sender address and app password. |
| `LOG_LEVEL` | `info` (default). `debug` adds per-event detail for socket traffic. |

You don't need to set `NODE_ENV`, `CORS_ORIGIN`, `PUBLIC_API_URL` or `TRUST_PROXY`: the
production override sets them from `DOMAIN`.

If you use the optional integrations:

- **Google sign-in / Maps:** in Google Cloud Console, add `https://<DOMAIN>` to the OAuth
  client's *Authorized JavaScript origins*, and restrict the Maps key to that HTTP referrer.
- **Razorpay:** use live keys only after testing the full flow with test keys on this domain.
- **S3:** a private bucket and an IAM user that can only `s3:PutObject`/`s3:GetObject` on it.

Keep `.env` out of version control (it is in `.gitignore`) and readable only by you:
`chmod 600 .env`.

## 4. Start

```bash
docker compose -f docker-compose.yml -f docker-compose.prod.yml up -d --build
```

The first build takes a few minutes. Caddy requests a certificate as soon as the domain
resolves to the VM. Then check:

```bash
curl -fsS https://$DOMAIN/health            # {"status":"ok",...}
docker compose -f docker-compose.yml -f docker-compose.prod.yml ps
```

Open `https://<DOMAIN>` for the app, `https://<DOMAIN>/docs` for the API reference, and
`https://<DOMAIN>/admin` for the admin panel.

To save typing, put this in your shell profile on the server:

```bash
alias dc='docker compose -f docker-compose.yml -f docker-compose.prod.yml'
```

## 5. Operate

### Logs

Every service writes one JSON object per line to stdout. Each line has the `service`
name and, inside a request, the `requestId` (and `userId` once authenticated). The gateway
returns the same id in the `X-Request-Id` response header, so a user's bug report can be
traced across all services:

```bash
dc logs --since 1h | grep '"requestId":"<id from the header>"'
dc logs -f gateway | jq 'select(.level >= 40)'      # warnings and errors only
```

Passwords, tokens, OTPs, reset tokens and payment signatures are redacted before they are
written. Docker's default `json-file` driver grows without limit; cap it in
`/etc/docker/daemon.json`:

```json
{ "log-driver": "json-file", "log-opts": { "max-size": "20m", "max-file": "5" } }
```

### Updating

```bash
for d in ../VoyaGo-*; do git -C "$d" pull --ff-only; done
dc up -d --build
```

Services shut down gracefully on `SIGTERM` (in-flight requests and gRPC calls finish
first), so a rolling restart only drops open WebSocket connections, which the client
reconnects.

### Backups

All persistent state is in MongoDB (Redis only holds short-lived OTPs). A nightly dump,
kept for 14 days:

```bash
# /etc/cron.d/voyago-backup
0 3 * * * root cd /opt/voyago/VoyaGo-Infra && docker compose exec -T mongo mongodump --archive --gzip > /var/backups/voyago-$(date +\%F).archive.gz && find /var/backups -name 'voyago-*.archive.gz' -mtime +14 -delete
```

Copy the dumps off the machine (for example with `rclone` to object storage). Restore with
`docker compose exec -T mongo mongorestore --archive --gzip --drop < backup.archive.gz`.
Test a restore once; an untested backup isn't a backup.

### Health

`/health` is the gateway's liveness check, and Compose restarts unhealthy or crashed
containers. For outside monitoring, point an uptime checker (UptimeRobot, Better Stack,
Healthchecks.io) at `https://<DOMAIN>/health`.

## 6. Security checklist

- [ ] Firewall allows only 22, 80, 443. MongoDB and Redis are not published (the override
      removes their ports).
- [ ] SSH by key only, root login disabled, automatic security updates on.
- [ ] JWT secrets are random, at least 32 bytes, different from each other, and not reused
      from development.
- [ ] Admin password is unique and long.
- [ ] `NODE_ENV=production` (set by the override): emails are really sent and never logged.
- [ ] `TRUST_PROXY=1` (set by the override): rate limits apply per client IP. Never set it
      when the gateway is exposed without a proxy, or clients could spoof their IP.
- [ ] Google OAuth origins and Maps key restricted to your domain.
- [ ] Backups run, are copied off the host, and a restore has been tested.

## 7. Growing past one host

The services are stateless apart from the gateway's open WebSockets, so the usual next steps
are:

| Concern | Move to |
| --- | --- |
| Database | MongoDB Atlas (managed backups, replica set). Set each service's `MONGO_URI`. |
| Redis | A managed Redis (Upstash, ElastiCache, Redis Cloud). Set `REDIS_URL`. |
| Images | Build in CI and push to a registry (GHCR) instead of building on the host. |
| Several gateway instances | Socket.IO needs the [Redis adapter](https://socket.io/docs/v4/redis-adapter/) so a message reaches a user connected to another instance, and sticky sessions at the load balancer. |
| Services | Any container platform (ECS, Cloud Run, Kubernetes, Fly.io). Each service is configured only through environment variables, and gRPC addresses are `*_SERVICE_ADDR`. Keep gRPC on a private network, since the services trust the gateway. |
