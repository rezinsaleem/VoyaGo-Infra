# VoyaGo

[![CI](https://github.com/rezinsaleem/VoyaGo-Infra/actions/workflows/ci.yml/badge.svg)](https://github.com/rezinsaleem/VoyaGo-Infra/actions/workflows/ci.yml)

VoyaGo is a carpooling platform. Drivers publish rides, passengers search for them by
route and date, book seats and pay online, and the two sides chat in real time. Admins
verify user IDs and moderate users and rides.

It is built as a set of TypeScript microservices behind an API gateway. The services talk
to each other over gRPC, and the browser talks to the gateway over REST and Socket.IO.

![Searching Kannur to Kochi, picking a ride and opening the booking page](https://github.com/rezinsaleem/VoyaGo-Client/raw/main/docs/screenshots/demo.gif)

More screenshots, desktop and phone, are in the [client README](https://github.com/rezinsaleem/VoyaGo-Client#readme).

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
| [VoyaGo-Client](../VoyaGo-Client) | React SPA (Vite, Tailwind, Redux Toolkit, React Router, Google Maps) | 5173 |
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
- **Cancelling refunds every paid seat, exactly once.** The write that cancels a ride
  also marks each paid seat's refund as pending, so none can be forgotten. One worker at
  a time claims a seat; the amount comes from Razorpay's own record of what is already
  refunded, so a worker that dies between refunding and recording never refunds twice.
  The booking's ledger entries are reversed under a separate idempotency key, and
  failed refunds are retried every five minutes, up to five times.
- **Passengers can cancel, on clear terms.** Until 24 hours before departure (Indian
  time) every paid seat is refunded in full through the same refund path; after that
  the passenger can still cancel, without a refund. The seats go back on sale in one
  write that only applies if the passenger still holds exactly the seats that were
  read, and a cancelled booking's payment can never book a seat again.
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
  15 minutes (configurable). Behind a proxy, `TRUST_PROXY` makes the limit apply per
  client rather than to the proxy.
- **No internals in errors.** Failed downstream calls map to an HTTP status, and only a
  service's own validation message reaches the browser, never addresses or stack traces.

## Observability

- **Structured logs.** Every service writes JSON lines (pino) with its `service` name.
  Secrets (passwords, tokens, OTPs, reset tokens, payment signatures, auth headers) are
  redacted by the logger itself, not by convention.
- **Request tracing.** The gateway assigns each request an id (or keeps a valid incoming
  `X-Request-Id`), returns it in the response, and forwards it as gRPC metadata. Each
  service logs every RPC with that id, its status code and duration, so one user action
  can be followed across all services with a single `grep`. Socket.IO events get their
  own ids too.

```text
{"service":"api-gateway","requestId":"6f1c…","userId":"65f0…","req":{"method":"POST","url":"/api/ride/paymentSuccess/65f1…"},"res":{"statusCode":200},"responseTime":84,"msg":"request completed"}
{"service":"ride-service","requestId":"6f1c…","rpc":"PaymentSuccess","durationMs":61.2,"msg":"PaymentSuccess ok"}
```

## Testing and CI

Every backend repo runs the same CI on GitHub Actions: type check, lint, format check,
tests, build, and a Docker image build (the client: format check, lint, type check, tests, build, image). Integration tests run against real MongoDB and Redis
service containers, not mocks, because the properties that matter most are database
behaviour:

| Repo | What the tests prove |
| --- | --- |
| Ride | 10 concurrent bookings for the last seat produce exactly one booking; a replayed payment is a no-op; the wallet ledger stays correct under concurrent replays; geo search radius, day and status filters |
| User | OTPs are single-use, purpose-bound, expire, and lock after 5 attempts; reset tokens are hashed and single-use; login doesn't reveal which emails exist |
| Auth | An access token can't be used as a refresh token or the reverse; expiry, roles, rotation |
| Chat | Cursor pagination never skips or repeats messages, even with identical timestamps; unread counts |
| Gateway | Forged payment signatures and payments for another booking are rejected; ownership checks; no internal errors leak; the OpenAPI spec documents every route |

This repo's CI checks the stack as a whole: it checks out all seven repos, verifies the
gateway's proto copies match the services', and validates both Compose files. It also runs
weekly to catch drift.

## API reference

The gateway serves an OpenAPI 3.1 spec with Swagger UI at
[`/docs`](http://localhost:5000/docs) (spec at `/docs/openapi.json`), including the
Socket.IO chat events.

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
| http://localhost:5000/docs | API reference (Swagger UI) |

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

Every backend repo has the same scripts: `dev`, `build`, `start`, `typecheck`, `lint`,
`format` and `test`.

## Deployment

[docs/DEPLOYMENT.md](docs/DEPLOYMENT.md) covers running the stack on one host with
automatic HTTPS (`docker-compose.prod.yml` plus Caddy): configuration, logs, updates,
backups, a security checklist, and what to change when one host isn't enough.

## Roadmap

The project is being brought from prototype to production quality in phases.

- [x] **Phase 1: Foundation.** Typed and validated config, production builds, Dockerfiles,
      Compose stack, graceful shutdown, health check, linting, proto drift check.
- [x] **Phase 2: Security and correctness.** One token scheme, identity taken from the
      token, payments verified on the server, atomic seat booking, hardened OTP and reset
      flow, verified Google sign-in (see [Security model](#security-model)).
- [x] **Phase 3: Features.** Geo-indexed ride search, retry-safe wallet ledger,
      persistent real-time chat (rooms, acknowledgements, read receipts, typing, paging).
- [x] **Phase 4: Engineering quality.** Unit and integration tests against real
      MongoDB and Redis, GitHub Actions CI in every repo, structured logging with request
      tracing across services, OpenAPI docs, production Compose setup and deployment guide.
- [x] **Phase 5: Client.** Typed API layer with single-flight token refresh, pure session
      state, persisted publish-ride draft, lazy routes (entry bundle 698 kB to ~130 kB
      gzipped), accessible address combobox on Places API (New), Vite 7 and React Router 7
      with a clean `npm audit`, Vitest suite.
- [x] **Redesign.** Every screen redrawn in one visual system with scroll motion that
      respects reduced-motion settings, documented in the client's DESIGN.md; place search
      works without a Maps key.
- [x] **Ride history.** `GetUserRides` RPC and `GET /api/ride/my-rides`: rides a user
      drives or booked, newest first, from two indexes; passengers see seat counts, never
      other passengers. A Trips tab in the profile, and any past ride opens its plan.
- [x] **Cancellation refunds.** A driver's cancellation refunds every paid seat through
      Razorpay, reverses the ledger, emails the passenger and shows the refund in their
      Trips; see [Security model](#security-model).
- [x] **Passenger cancellation.** Cancel a booking from Trips: full refund until 24
      hours before departure, seat back on sale either way.
- [x] **Change emails.** The driver is emailed when a passenger cancels (seats freed,
      refunded or not); booked passengers are emailed when the driver changes the time,
      car or note.
- [ ] **Live demo.** Deploy following [docs/DEPLOYMENT.md](docs/DEPLOYMENT.md).
- [x] **Ride editing.** `UpdateRide` RPC and `PUT /api/ride/updateRide/:id`: drivers change
      the day, time, seats, price, car or note. Once anyone has booked, the price and day
      are fixed and seats can't drop below those booked; the write only lands if the
      booking count is unchanged, so a seat booked mid-edit can't be lost. Same-day
      schedule clashes are checked as real intervals with a two-hour gap.
