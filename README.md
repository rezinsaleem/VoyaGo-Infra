# VoyaGo

VoyaGo is a carpooling platform. Drivers publish rides, passengers search for them by
route and date, book seats and pay online, and the two sides chat in real time. Admins
verify user IDs and moderate users and rides.

It is built as a set of TypeScript microservices behind an API gateway. The services talk
to each other over gRPC, and the browser talks to the gateway over REST and Socket.IO.

This repository holds what ties the services together: the Docker Compose stack, shared
configuration, and cross-repo checks.

## Architecture

```mermaid
flowchart LR
  Browser["React client<br/>(Vite, Redux Toolkit)"]

  subgraph Edge
    GW["API Gateway<br/>Express + Socket.IO"]
  end

  subgraph Services["gRPC services"]
    AUTH["Auth Service<br/>JWT validation, refresh"]
    USER["User Service<br/>accounts, OTP, admin"]
    RIDE["Ride Service<br/>publish, search, booking, wallet"]
    CHAT["Chat Service<br/>messages"]
  end

  MONGO[("MongoDB<br/>one database per service")]
  REDIS[("Redis<br/>OTP store")]

  Browser -- "REST /api/*" --> GW
  Browser <-- "WebSocket" --> GW
  GW -- gRPC --> AUTH
  GW -- gRPC --> USER
  GW -- gRPC --> RIDE
  GW -- gRPC --> CHAT
  USER --> MONGO
  USER --> REDIS
  RIDE --> MONGO
  CHAT --> MONGO

  RIDE -. "Distance Matrix" .-> GMAPS["Google Maps"]
  GW -. "orders" .-> RZP["Razorpay"]
  GW -. "uploads" .-> S3["AWS S3"]
```

| Repository | Role | Port |
|---|---|---|
| [VoyaGo-Client](../VoyaGo-Client) | React SPA (Vite, Tailwind, Redux Toolkit, Google Maps) | 5173 |
| [VoyaGo-ApiGateway](../VoyaGo-ApiGateway) | REST and WebSocket entry point; auth checks, uploads, payments | 5000 |
| [VoyaGo-User-Service](../VoyaGo-User-Service) | Registration, login, OTP, profiles, admin user management | 50001 |
| [VoyaGo-Auth-Service](../VoyaGo-Auth-Service) | Token validation and refresh | 50002 |
| [VoyaGo-Ride-Service](../VoyaGo-Ride-Service) | Ride publishing, search, booking, wallet ledger | 50003 |
| [VoyaGo-Chat-Service](../VoyaGo-Chat-Service) | Chat persistence (in progress) | 50004 |
| **VoyaGo-Infra** (this repo) | Docker Compose, shared env, cross-repo checks | |

**Design notes**

- **Database per service.** Each service owns its MongoDB database, so no service reads
  another's data directly; all access goes through gRPC.
- **gRPC contracts.** Each service owns its `.proto` file, and the gateway keeps a copy of
  each. `scripts/check-protos.sh` fails if a copy drifts from the owning service's version.
- **Fail-fast configuration.** Every service validates its environment with zod at startup
  and exits with a list of what is missing. Third-party keys (Maps, Razorpay, S3, SMTP) are
  optional: the stack boots without them, and only the feature that needs a key reports
  that it is not configured.

## Quick start

Requirements: Docker with Compose v2. Clone all the repos into one folder:

```
voyago/
├── VoyaGo-Infra/          ← this repo
├── VoyaGo-ApiGateway/
├── VoyaGo-Auth-Service/
├── VoyaGo-Chat-Service/
├── VoyaGo-Client/
├── VoyaGo-Ride-Service/
└── VoyaGo-User-Service/
```

Then:

```bash
cd VoyaGo-Infra
cp .env.example .env        # the Required block is enough to boot
docker compose up --build
```

| URL | What |
|---|---|
| http://localhost:5173 | Web client |
| http://localhost:5000/health | Gateway health check |

Without SMTP credentials, OTP emails are printed to the User Service log instead of being
sent:

```bash
docker compose logs -f user-service
```

### Running a service outside Docker

Each service runs on its own against local MongoDB and Redis:

```bash
cd ../VoyaGo-User-Service
cp .env.example .env
npm install
npm run dev          # tsx watch mode
```

Every backend repo has the same scripts: `dev`, `build`, `start`, `typecheck`, `lint` and
`format`.

## Roadmap

The project is being brought from prototype to production quality in phases.

- [x] **Phase 1: Foundation.** Typed and validated config, production builds, Dockerfiles,
      Compose stack, graceful shutdown, health check, linting, proto drift check.
- [ ] **Phase 2: Security and correctness.** One JWT scheme (separate access and refresh
      secrets, user identity passed to the services), Razorpay signature checks on the
      server, ownership checks on ride actions, OTP-gated password reset.
- [ ] **Phase 3: Features.** Geo-indexed ride search, booking that stays correct when
      several passengers book at once, persistent real-time chat.
- [ ] **Phase 4: Engineering quality.** Unit and integration tests (Testcontainers),
      GitHub Actions CI, structured logging with request IDs, OpenAPI docs, a deployed demo.
- [ ] **Phase 5: Client.** Typed API layer, state cleanup, code splitting, accessibility.
