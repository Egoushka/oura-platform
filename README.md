<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/readme/banner-dark.svg">
  <img alt="oura-platform: A self-hosted warehouse that copies your Oura Ring data into your own Postgres/TimescaleDB, to query with SQL, Grafana and an MCP server next to your calendar and tags." src=".github/readme/banner-light.svg" width="100%">
</picture>

<p>
  <a href="https://github.com/Egoushka/oura-platform/actions/workflows/ci.yml"><img alt="CI" src="https://github.com/Egoushka/oura-platform/actions/workflows/ci.yml/badge.svg"></a>
  <a href="LICENSE"><img alt="Licence: Apache-2.0" src="https://img.shields.io/badge/licence-Apache--2.0-5f5a51"></a>
</p>

A self-hosted warehouse that copies your Oura Ring data into your own Postgres/TimescaleDB, to query with SQL, Grafana and an MCP server next to your calendar and tags.

**Status: pre-1.0 ([releases](https://github.com/Egoushka/oura-platform/releases)).** OAuth, storage, backfill and the scheduled poll, three Grafana dashboards, calendar and tag importers and an MCP server over the warehouse are built; what is tested, partial or not built is listed with its evidence in [docs/guide/status.md](docs/guide/status.md). Webhooks are deliberately skipped: they are a latency optimisation on a pipeline that already works, and Oura's nightly data lands mid-morning either way.

Oura's app shows you your own data one metric at a time. This keeps every document Oura returns, verbatim, in a database you own, so it can be joined against what Oura never sees (calendar load and tags today; training, bedroom CO2, body composition and glucose are on the roadmap) and asked questions in SQL, in Grafana, or by a language model through MCP. It runs on one host under Docker Compose: three small services (ingest, api, mcp), one database, no Kubernetes.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/readme/demo-dark.svg">
  <img alt="Terminal recording: the Oura client tests, run offline against recorded sandbox responses" src=".github/readme/demo-light.svg">
</picture>

<sub>A real run of the Oura client suite in a checkout, recorded by the README kit: the tests replay responses recorded from Oura's sandbox (see <a href="docs/guide/status.md">status</a>), so they need no Oura account, no network and no Docker. The first command lists the authorization and scope tests; the second is the summary line.</sub>

## Quickstart

You need the .NET 11 SDK and git. This clones the repository, builds it and runs the Oura client test suite. It needs no Oura account, no network after the package restore and no Docker, because the tests replay responses recorded from Oura's sandbox.

```sh
git clone --depth 1 https://github.com/Egoushka/oura-platform && cd oura-platform
dotnet test tests/OuraPlatform.Oura.Tests
```

### Run it on your own Oura data

This needs an Oura account with a ring, an Oura application you register yourself (client id and secret), Docker with the Compose plugin and a browser on the same machine. The stack pulls its images from `ghcr.io/egoushka`, so no .NET SDK is needed for it.

```text
1. Register an application at https://developer.ouraring.com with the redirect URI
   http://localhost:8080/oauth/callback
2. git clone https://github.com/Egoushka/oura-platform && cd oura-platform
3. ./setup.sh --grafana       # asks for the client id and secret, writes .env, starts the stack
4. Open http://localhost:8080/oauth/start and approve at Oura.
5. docker compose logs -f ingest      # the backfill runs newest-first
```

[docs/guide/quickstart.md](docs/guide/quickstart.md) walks through each step with troubleshooting. If something is off, `./scripts/doctor.sh` prints one redacted markdown report (setting names only, never values; it sends nothing anywhere) to paste into an issue.

## What it does

- **Stores every Oura document verbatim** in `oura_raw`; every other table is a projection rebuilt from it with `--reproject`, without calling the API again.
- **Authorizes with OAuth and keeps the token alive.** Oura's refresh token is single-use, so the refresh runs inside a transaction that locks the token row.
- **Backfills and then polls.** The backfill walks newest-first and resumes after a restart; once done, a reconcile job re-fetches a trailing 7 days every 6 hours.
- **Joins Oura against your own context.** Calendar events (any iCalendar URL) and Oura tags land in one `context` table that the dashboards and queries read next to `daily`.
- **Ships three Grafana dashboards**, provisioned from `grafana/dashboards/` behind a compose profile.
- **Answers questions over MCP.** Seven read-only tools return aggregates computed from the warehouse.

## What it does not do

- No webhooks: Oura's webhook path is not built ([status](docs/guide/status.md)).
- No Personal Access Tokens: Oura deprecated them in December 2025 and there is no PAT code path in this repo.
- No second ingest instance: the refresh token is single-use, so two instances against one Oura app would spend each other's token.
- No medical advice: this is a personal data tool, not a medical device.
- The MCP server never calls Oura, holds no credential and cannot write.
- Not yet built: Home Assistant and environment sensors, Polar H10 ingest, local BLE, body metrics and CGM (the roadmap in [CLAUDE.md](CLAUDE.md#roadmap)).

## What it stores

`oura_raw` is the source of truth: every document Oura returns, verbatim, as jsonb. Everything else
is a projection that can be rebuilt from it without re-calling the API.

| Table | What is in it |
|---|---|
| `oura_raw` | Every document, verbatim, keyed on `(doc_type, doc_id)` |
| `daily` | One wide row per day — scores, HRV, resting HR, temperature deviation, SpO₂, stress, VO₂max, steps |
| `sleep_series` | The 5-minute HRV and heart-rate arrays from each night, one row per interval |
| `hypnogram` | One row per 5-minute sleep phase (1=deep 2=light 3=REM 4=awake) |
| `hr_samples` | Daytime heart rate, sparse and irregular by design |
| `ring_battery` | Battery level over time |
| `sleep_sessions`, `workouts`, `tags` | Event documents |
| `context` | **The reason this exists.** Calendar meetings and Oura's own tags, keyed and upsertable, joined against `daily` |

Plus four rollup views: `sleep_nightly`, `hr_daily`, `hypnogram_nightly`, `context_daily`.

### Context

Two importers fill `context`, and neither needs an API credential. The calendar one is off until you uncomment the `Context__Calendars__0__*` block in `.env`:

- **Calendar** — any iCalendar URL, typically Google's private "Secret address in iCal format".
  Recurring events are expanded per occurrence, all-day events skipped, and anything that has left
  the feed is pruned, because a cancelled meeting simply stops appearing rather than being marked
  deleted.
- **Oura tags** — `enhanced_tag` is already in `oura_raw`; this projects it into the same table so a
  caffeine tag and a calendar meeting answer the same query.

`context_daily` is what the dashboards read: events, hours, and **`last_end_hour` in local time** —
an 18:00–20:30 call does not *start* after 19:00 but certainly ends after it.

---

## Setup

Full walkthrough with troubleshooting: [docs/guide/quickstart.md](docs/guide/quickstart.md).

### 1. Register an Oura application

At <https://developer.ouraring.com> (<https://cloud.ouraring.com/oauth/applications> also works;
it is unclear which is canonical). Free, no approval needed — unapproved apps are capped at 10
users, which is nine more than this needs. Register the redirect URI Oura will compare verbatim:

```
http://localhost:8080/oauth/callback
```

> Personal Access Tokens do not work. They were deprecated in December 2025 and there is no PAT
> code path in this repo. Several sources report that Gen3+ rings also need an active Oura
> Membership for API access; that is unverified against Oura's developer docs.

### 2. Configure and 3. Start

```bash
./setup.sh --grafana     # asks for client id/secret, generates passwords, writes .env, starts the stack
```

Or by hand: `cp .env.example .env`, fill in `Oura__ClientId`, `Oura__ClientSecret`, `POSTGRES_PASSWORD`,
then `docker compose up -d` (add `--profile grafana` for Grafana). Images come from
`ghcr.io/egoushka`; to build from source use `-f docker-compose.yml -f compose.build.yml up -d --build`.
Set `Oura__BackfillFrom` to roughly when you got the ring.

**Leave `Oura__Scopes` alone unless you know better than the 401s.** The default is the set Oura's
API actually enforces, which is not the set its OpenAPI spec declares. The authorize endpoint
accepts unknown scope names without complaint, so a typo there consents cleanly and then fails four
collections at fetch time.

The ingest container applies the migrations, then waits and logs a warning until a token exists.
That is expected.

### 4. Authorize — one browser round-trip

Open <http://localhost:8080/oauth/start>. Approve at Oura. You land back on a page confirming the
token is stored, and ingest starts on its next cycle.

```bash
docker compose logs -f ingest
```

The backfill walks newest-first, so Grafana has recent data long before the 2020 windows finish.
Progress is recorded per window in `ingest_window`; killing the container and restarting resumes
rather than starting over.

### 5. Ask it questions

Which MCP server to use: [docs/guide/mcp.md](docs/guide/mcp.md) (this repo's `mcp` with seven analysis tools, or [oura-mcp-app](https://github.com/Egoushka/oura-mcp-app) for interactive charts).

The `mcp` container speaks MCP over HTTP at `/mcp`, against the warehouse rather than against
Oura's API — proxying the API would only reproduce the phone app in text form; the value is in
joining the ring against everything else. Point a client at it:

```json
{ "mcpServers": { "oura": { "url": "http://localhost:8081/mcp" } } }
```

Seven tools, all read-only, all returning aggregates — never a 5-minute array:

| Tool | Answers |
|---|---|
| `coverage` | What is actually held, and the catalogue of metric names the others take |
| `context_kinds` | What non-Oura context exists to correlate against |
| `compare_periods` | One metric over a range, against a baseline range |
| `correlate` | One metric split by whether something happened, with a day lag |
| `outlier_nights` | The days furthest from the series mean, both directions |
| `weekly_digest` | Every metric for a week, beside the week before |
| `night_detail` | One night as phase minutes and hour-long HRV/HR bands |

`coverage` and `context_kinds` exist so an empty answer can be read as *no data* rather than *no
effect*. Every comparison reports a direction that already accounts for metrics where lower is
better, and flags a window too thin to mean anything.

It holds no Oura credential and cannot write. The container needs only the connection string.

### 6. Grafana

Optional, behind a compose profile: `docker compose --profile grafana up -d`, then
<http://localhost:3000> (user `admin`, password `GRAFANA_ADMIN_PASSWORD` from `.env`). The datasource
and the three dashboards in `grafana/dashboards/` are provisioned.

To use a Grafana you already run, copy the dashboards into its provisioning directory; they read a
Postgres datasource by uid `oura-timescaledb`, which `grafana/provisioning/datasources/timescaledb.yml`
defines. Verify the panels against a running Grafana with:

```bash
GRAFANA_ADMIN_PASSWORD=... ./grafana/verify-dashboards.py
```

Something wrong? [Troubleshooting](docs/guide/troubleshooting.md).

---

## Operating it

```bash
docker compose logs -f ingest          # backfill and reconcile progress
docker compose ps                      # /healthz drives the api healthcheck
curl -s localhost:8080/healthz         # Degraded until the handshake is done — still a 200
curl -s localhost:8081/healthz         # Degraded until ingest has backfilled anything to read
```

## Publishing

Pushing a `v*` tag runs `.github/workflows/release-images.yml`, which publishes multi-arch (`amd64`, `arm64`) images to
`ghcr.io/egoushka/oura-{ingest,api,mcp}`; `docker-compose.yml` pulls them. To build from source use
`docker compose -f docker-compose.yml -f compose.build.yml up -d --build`. By hand (amd64 only):

```bash
./scripts/publish.sh 0.1.0
```

It refuses to run on a dirty tree, runs the tests before pushing, builds `linux/amd64` regardless
of the machine you run it on, and prints each published digest for the record.

Once backfilled, the reconcile job re-fetches a trailing 7 days every 6 hours. That window is not
padding: nightly data lands mid-morning the following day, and Oura amends recent days after the
fact — a bedtime edit rewrites a sleep period that was already ingested.

### Re-authorizing

If ingest logs `Oura authorization is unrecoverable` and exits, the token pair rotated at Oura's
end but failed to persist locally. Visit `/oauth/start` again; nothing else is lost, because
`oura_raw` is untouched.

### Changing a projection

Edit `DocumentProjector`, then re-project from stored payloads instead of re-downloading history —
that is what `oura_raw` is for:

```bash
docker compose run --rm ingest --reproject                 # everything
docker compose run --rm ingest --reproject sleep daily_spo2 # named collections only
```

It applies pending migrations, rebuilds the typed tables and exits without touching the API. The
ingest loop does not start, so it is safe to run against a stopped stack.

### Moving to another host

```bash
./scripts/export-warehouse.sh
```

Dumps `oura_raw` and `ingest_window` only, and prints the restore commands. The projections are
deliberately left out — the receiving side runs `--reproject` and derives them against whatever
schema it is on, rather than inheriting tables built by an older projector.

`oauth_tokens` is deliberately left out too. **Never run two ingests against one Oura app**: the
refresh token is single-use, one instance will spend it, and the other is left holding a token
Oura has already invalidated. Stop the old one before starting the new one.

---

## Development

```bash
dotnet build
dotnet test tests/OuraPlatform.Oura.Tests       # no credentials, no network, no Docker
dotnet test tests/OuraPlatform.Storage.Tests    # needs a Docker daemon (Testcontainers)
dotnet run --project src/OuraPlatform.Api
```

Before committing, enable the hooks: `git config core.hooksPath .githooks`, then copy
`.private-terms.example` to `.private-terms` and list what must never appear here.

The Oura test suite replays responses recorded from Oura's sandbox, which needs no credentials —
it accepts any string as an `Authorization` header. Re-record them with:

```bash
./tests/record-sandbox-fixtures.sh
```

If Oura adds a field, the re-recorded fixture fails `Model_binds_every_field_the_sandbox_returns`
until a model binds it or it is explicitly ignored. That failure is the point.

**Do not calibrate anything on sandbox data.** It lies about at least four things — see
[docs/oura-api-notes.md](docs/oura-api-notes.md).

### Layout

```
src/OuraPlatform.Oura/      API client: models, OAuth, paging, rate-limit handling
src/OuraPlatform.Storage/   Dapper repositories, DbUp runner, COPY writers, token store
src/OuraPlatform.Ingest/    Worker: backfill + reconcile
src/OuraPlatform.Api/       Minimal API: /oauth/*, /healthz, webhook stub
src/OuraPlatform.Mcp/       MCP server over the warehouse: /mcp, /healthz
db/migrations/              Numbered SQL, embedded into OuraPlatform.Storage at build
grafana/                    Provisioning and dashboards, version-controlled
docs/                       API notes, ADRs
```

---

## Design notes worth knowing before changing anything

- **The refresh token is single-use and rotates.** Every refresh response carries a new one and
  kills the old. `OuraTokenStore.RefreshAsync` therefore runs the HTTP exchange *inside* a
  transaction holding `SELECT ... FOR UPDATE` on the token row, and refuses to continue if the
  write fails. This is the most correctness-critical code in the repo; read the class comment
  before touching it.
- **No EF Core** — [docs/adr/0001-no-ef-core.md](docs/adr/0001-no-ef-core.md).
- **Single ingest instance.** No distributed locking. Two replicas would race to spend the same
  single-use refresh token.
- **Missing ≠ zero.** Non-wear days produce absent rows and unmeasured intervals produce nulls.
  Nothing synthesises a zero, because a zero looks plausible in an average and a null does not.
- **The MCP server reads the warehouse, never the API,** and every tool returns an aggregate. The
  caller is a language model: a night is ~200 samples it would only average back down again. Metric
  names reach SQL by interpolation, so they come from the fixed whitelist in `DailyMetric` and
  nothing else.
- **Dapper matches a record's constructor parameters positionally against the reader's columns,**
  and will not narrow `bigint` to `int`. A column out of order or a bare `count(*)` throws at
  runtime about a missing constructor, having compiled and deployed perfectly happily. Alias *and*
  order the columns, and cast counts to `::int`.
- **Rollups are plain views, not continuous aggregates.** A day is ~300 heart-rate rows and a night
  ~200 sleep-series rows; materialising that buys nothing and `time_bucket` would cut nights in
  half at midnight. The reasoning is in `db/migrations/0003_rollups.sql`.

---

## Help and feedback

- Something broke or unclear: [open an issue](https://github.com/Egoushka/oura-platform/issues/new/choose). Run `./scripts/doctor.sh` first and paste its report.
- Questions and ideas: [Discussions](https://github.com/Egoushka/oura-platform/discussions).
- A security problem: [report it privately](https://github.com/Egoushka/oura-platform/security/advisories/new), not in a public issue ([SECURITY.md](SECURITY.md)).
- Docs: [docs/guide](docs/guide/index.md), also at <https://hrabovskyi.online/projects/oura-platform/docs/>.

## License

Apache-2.0: see [LICENSE](LICENSE) and [NOTICE](NOTICE).

Not affiliated with or endorsed by Oura; "Oura" is a trademark of its owner. This is a personal
data tool, not a medical device, and nothing it shows is medical advice.
