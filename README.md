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
    RIDE["Ride Service<br/>publish, geo search, booking, wallet"]
    CHAT["Chat Service<br/>messages, inbox, read receipts"]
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
| [VoyaGo-Chat-Service](../VoyaGo-Chat-Service) | Messages, paginated history, inbox, read receipts | 50004 |
| **VoyaGo-Infra** (this repo) | Docker Compose, shared env, cross-repo checks | |

**Design notes**

- **Database per service.** Each service owns its MongoDB database, so no service reads
  another's data directly; all access goes through gRPC.
- **gRPC contracts.** Each service owns its `.proto` file, and the gateway keeps a copy of
  each. `scripts/check-protos.sh` fails if a copy drifts from the owning service's version.
- **Geo search runs in the database.** Rides store GeoJSON start and end points with
  2dsphere indexes. A search is one MongoDB query: rides on that day whose start is
  within 30 km of yours and whose end is within 30 km of your destination, ranked by
  distance. This replaced a loop that made two paid Google Distance Matrix calls per
  ride.
- **Real-time chat.** Socket.IO runs at the gateway, and the Chat Service owns the data.
  Each user has a room, so every open tab of the sender and recipient gets the message
  once it has been saved. Nothing is broadcast to other users. Sends are acknowledged
  (or rejected with a reason), rate limited per socket, and checked for length and
  recipient. History is paged with a cursor; the inbox shows unread counts and senders
  get read receipts.
- **Retry-safe ledger.** Each wallet entry is unique per payment. When a confirmation is
  retried, it completes a ledger that a crash left half-written, never writes it twice,
  and doesn't send the emails again.
- **Fail-fast configuration.** Every service validates its environment with zod at startup
  and exits with a list of what is missing. Third-party keys (Maps, Razorpay, S3, SMTP) are
  optional: the stack boots without them, and only the feature that needs a key reports
  that it is not configured.

## Security model

- **Tokens.** The User Service issues a 15-minute access token and a 7-day refresh
  token. They are signed with different secrets and carry a `typ` claim, so one can never
  be used as the other. The Auth Service verifies access tokens for the gateway and
  rotates refresh tokens. Admin tokens last 8 hours and can't be refreshed.
- **Identity comes from the token.** The gateway attaches the verified user to the
  request, and handlers use that instead of ids in the body or URL. A ride's driver is
  whoever published it, only the driver can cancel it, and profile routes only accept
  your own id.
- **Payments are verified on the server.** The order amount is taken from the ride's
  price. On confirmation the gateway checks the Razorpay HMAC signature, then fetches the
  order to confirm it belongs to this ride and passenger. The client only sends
  Razorpay's ids and signature.
- **Booking is atomic and idempotent.** The seat check, the decrement and adding the
  passenger happen in one MongoDB update keyed on the payment id. When ten passengers
  race for the last seat, exactly one gets it, and a replayed payment is ignored.
- **One-time passwords.** Codes are generated with `crypto.randomInt`, are tied to a
  purpose (sign-up or reset), expire after 10 minutes, are single-use, and are discarded
  after 5 wrong guesses. A verified reset code returns a single-use reset token, and the
  password can only be changed with that token.
- **Google sign-in.** The ID token is verified with Google (signature, audience, expiry);
  an email sent by the client is never trusted.
- **Less information leaked.** Login gives the same answer for an unknown email and a
  wrong password, and forgot-password doesn't reveal whether an account exists.
  Responses never include ID documents, and only the driver sees passengers' phone
  numbers. Passwords, tokens and OTPs are never logged.
- **Rate limits.** Login, OTP, reset and refresh endpoints allow 20 requests per IP per
  15 minutes (configurable).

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
- [x] **Phase 2: Security and correctness.** One token scheme, identity taken from the
      token, payments verified on the server, atomic seat booking, hardened OTP and reset
      flow, verified Google sign-in (see [Security model](#security-model)).
- [x] **Phase 3: Features.** Geo-indexed ride search, retry-safe wallet ledger,
      persistent real-time chat (rooms, acknowledgements, read receipts, typing, paging).
- [ ] **Phase 4: Engineering quality.** Unit and integration tests (Testcontainers),
      GitHub Actions CI, structured logging with request IDs, OpenAPI docs, a deployed demo.
- [ ] **Phase 5: Client.** Typed API layer, state cleanup, code splitting, accessibility.
