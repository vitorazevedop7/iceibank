# ICEIBank

English · [Português](README.pt-BR.md)

A simplified bank split across 3 independent branch servers, where every transfer between
branches is a distributed transaction (two-phase commit) that survives crashes. Individual
project for the Distributed Systems course at PUC Minas (Brazil), built over four sprints in
the second half of 2026. Each sprint added one distributed systems concept on top of the
previous code.

| Sprint | Topic | Distributed systems concept |
|--------|-------|-----------------------------|
| 1 | REST API, MVC, JWT auth | Lamport logical clock |
| 2 | Pub/sub messaging (RabbitMQ) | Vector clocks, dead-letter queue |
| 3 | Flutter mobile app | Leader election (Bully), offline-first sync |
| 4 | Containers and local cloud | Distributed transactions (2PC), crash recovery |

Code identifiers, logs and the design write-up are in Portuguese (for example, `agencia` =
branch, `coordenador` = coordinator, `participante` = participant, `conta` = account).

## Demo

Narrated and captioned demo videos (Google Drive, in Portuguese):

- Sprint 4 (2PC, failure scenarios, blocking, LocalStack pipeline, 6.6 min):
  https://drive.google.com/file/d/1NA2F528wsA7X-YaOGcXskuA3wmIUNDBf/view?usp=drive_link
- Sprint 3 (leader election, Flutter app, offline sync, 7.8 min):
  https://drive.google.com/file/d/1Nv0f63_q6d98vEIBSkjeXeH-HFnOyD9O/view?usp=sharing
- Sprint 2: https://drive.google.com/file/d/1o0iDUWmXVWTNY_zbuLkg9JuUGPX5-Kyc/view?usp=sharing
- Sprint 1: https://drive.google.com/file/d/1Dtzv3RyZx0dm33Ogu5a_OrFzn73XzvO4/view?usp=sharing

A cross-branch transfer committed through 2PC. Branch 0 receives the request and forwards it
to the leader (branch 2), which runs both phases. The logs show votes and decisions stamped
with vector clocks:

![2PC commit](evidencias/sprint4/2pc-commit.png)

The Flutter app detecting a stale offline write. A withdrawal queued in airplane mode is
rejected (HTTP 409) because the account changed on the server in the meantime:

![Offline sync conflict](evidencias/sprint3/app-conflito.png)

More screenshots, one per scenario, are in [`evidencias/`](evidencias/) (folders
`sprint1` to `sprint4`).

## Features

- Accounts are partitioned (not replicated) across 3 branches: account `id % 3` owns it.
- Deposit, withdraw and transfer over a JWT-protected REST API, with a React web client and a
  Flutter mobile client.
- Any branch accepts a transfer. The elected leader coordinates every transfer as a
  two-phase commit between the debit branch and the credit branch.
- Durable state per branch, crash recovery and reproducible fault injection at 4 points of
  the protocol.
- Every event is stamped with a vector clock. A log merger rebuilds the causal timeline and
  lists concurrent event pairs.
- A serverless receipt pipeline (SNS, SQS, Lambda, S3, DynamoDB, API Gateway) running on
  LocalStack, fed through a transactional outbox.

## Architecture

```mermaid
flowchart LR
    Web[React web client] --> A0
    App[Flutter app<br/>SQLite cache + offline queue] --> A0
    subgraph Branches [3 FastAPI branches, Docker Compose]
        A0[Branch 0] <--> A1[Branch 1]
        A1 <--> A2[Branch 2<br/>leader]
        A0 <--> A2
    end
    A2 -- "phase 1: prepare / phase 2: decide" --> A0
    A2 -- "phase 1: prepare / phase 2: decide" --> A1
    A2 -- "outbox" --> SNS
    subgraph LocalStack
        SNS --> SQS --> L1[Lambda: generate receipt] --> S3[(S3 + DynamoDB)]
        GW[API Gateway] --> L2[Lambda: get receipt] --> S3
    end
```

1. A client sends `POST /transferencias` to any branch. If that branch is not the leader, it
   forwards the request to the leader elected by the Bully algorithm.
2. Phase 1: the leader sends `/2pc/preparar` to the branch that owns the source account
   (debit) and to the branch that owns the destination account (credit). A participant that
   votes YES reserves the amount and writes that promise to disk before it answers.
3. The leader writes the decision (COMMIT or ABORT) to disk. This is the point of no return.
4. Phase 2: the leader sends `/2pc/decidir` and keeps re-delivering the decision until every
   participant confirms.
5. Off the critical path, the result goes to SNS, then SQS, then a Lambda that stores the
   receipt in S3 and DynamoDB. A second Lambda behind API Gateway serves
   `GET /comprovantes/{txId}`.

Internal routes (`/bully/*` and `/2pc/*`) require a shared `x-token-interno` header.
`GET /bully/lider` stays public so the app can show the current leader.

## Tech stack

- **Backend:** Python 3.12, FastAPI, async httpx, PyJWT (HS256), aio-pika (RabbitMQ), boto3
- **Infrastructure:** Docker Compose (one container and one volume per branch,
  `restart: on-failure`), LocalStack (SNS, SQS, Lambda, S3, DynamoDB, API Gateway),
  RabbitMQ on CloudAMQP or a local container
- **Web client:** React, TypeScript, Vite
- **Mobile client:** Flutter, SQLite for the local cache and the pending-operation queue
- **Tests:** pytest

## Key engineering decisions

**Two-phase commit coordinated by the Bully leader**
(`agencia/src/services/coordenador.py`, `participante.py`). In sprint 2, a cross-branch
transfer debited locally and published the credit to RabbitMQ. If the credit failed, the
debit stayed and money disappeared. Sprint 4 replaced that with 2PC, so a transfer either
applies on both branches or on neither. The same branch can be coordinator and participant
at once, and a transfer between two accounts of the same branch also runs through 2PC.

**Votes and decisions are durable.** A participant writes its YES vote, with the reserved
amount, to disk before replying. The coordinator writes the decision to disk before sending
it. Without the first write, a participant could vote YES, crash, and forget it promised the
money. Without the second, a coordinator could crash after telling one branch "commit" and
recover with no memory of it. Branch state is one JSON file per branch, written atomically
(temp file, `fsync`, `os.replace`), so a crash mid-write never leaves a half-written file.

**Reserve in phase 1, apply in phase 2.** A YES vote reserves the amount instead of
debiting it. The available balance excludes reservations, so the same money cannot back two
concurrent transfers, and an ABORT only has to release the reservation.

**Recovery with presumed abort.** When a coordinator restarts, any transaction still in
phase 1 (no decision on disk) is aborted. A participant that voted YES and never heard the
decision is "in doubt": it cannot abort on its own, so it periodically asks the coordinator.
If the coordinator has no record of the transaction, the answer is ABORT. Presuming abort is
safe because no participant can have applied a commit that was never written. The design
write-up also covers the classic 2PC blocking case (coordinator down after participants
voted YES) and shows it in a screenshot.

**Idempotent retries.** `POST /transferencias` and the offline sync endpoint accept an
`Idempotency-Key` header, so a client that retries after a timeout never moves money twice.
Phase 2 messages are idempotent too, because the coordinator re-delivers decisions until
they are acknowledged. The receipt Lambda is idempotent because SQS delivers at least once.

**Lamport, then vector clocks.** Sprint 1 stamped every operation with a Lamport clock.
Sprint 2 switched to vector clocks (one counter per branch), which can tell causally related
events from concurrent ones. `agencia/mesclar_logs.py` merges the logs of the 3 branches and
lists the causal send-to-credit pair of each transfer and the concurrent pairs.

**RabbitMQ with a dead-letter queue** (sprint 2, `agencia/src/services/mensageria.py`).
Branches publish and consume through a topic exchange, so a credit reaches a branch that was
offline when it was published. A message that fails twice goes to a dead-letter exchange
instead of being lost or retried forever. `agencia/mensagens_mortas.py` lists or re-queues
those messages. Since sprint 4, transfers use 2PC and RabbitMQ is optional.

**Offline-first Flutter app that rejects stale writes** (`app_mobile/`). The app caches
balances in SQLite and queues operations made offline. Each queued operation carries the
vector clock the app last saw for that branch. On reconnect it calls
`POST /contas/{id}/sincronizar`. If the branch's vector changed since then, the branch
refuses with HTTP 409 and returns the real state, and the user decides whether to apply the
operation on the real balance or discard it. This avoids silently applying a write based on
an outdated balance.

**Leader election with Bully** (`agencia/src/services/bully.py`). On startup each branch
starts an election, and the highest live id wins. A heartbeat (3 s by default) checks the
leader and starts a new election when it stops answering.

**Serverless receipts with a transactional outbox** (`serverless/`, `localstack/init.sh`).
The receipt event is saved as pending in the same atomic write as the 2PC decision. A
background loop publishes pending events to SNS until it succeeds. Without the outbox, a
coordinator crash between "decision written" and "event published" would lose the receipt
for good, and so would a LocalStack outage. The 2PC itself stays in long-running containers:
it needs durable local state and timers, which a stateless function does not have.

The full design write-up, with the reasoning for each decision, failure scenario walkthroughs
and trade-offs, is in [`RESPOSTAS.md`](RESPOSTAS.md) (in Portuguese).

## Testing

40 pytest tests in [`agencia/tests/`](agencia/tests/):

| File | Tests | Covers |
|------|-------|--------|
| `test_relogio_vetorial.py` | 14 | Vector clock rules and happened-before / concurrency comparison |
| `test_sincronizacao.py` | 9 | Offline sync endpoint: accept, 409 on stale vector, idempotency |
| `test_bully.py` | 7 | Bully election with 3 simulated branches in memory |
| `test_2pc.py` | 10 | Commit, abort, reservations, idempotent decisions, presumed abort, restart, outbox |

```bash
cd agencia && python -m pytest tests/ -v
```

**Fault injection.** Setting `FALHA_2PC_<branch id>` kills that branch with `os._exit(1)`
(no cleanup, like a real crash) at one exact point of the protocol:

| Point | Where the crash happens |
|-------|-------------------------|
| `participante-apos-votar` | Participant wrote its YES vote, before replying |
| `participante-antes-de-aplicar` | Participant received the decision, before applying it |
| `coordenador-antes-de-decidir` | Coordinator finished phase 1, before writing the decision |
| `coordenador-apos-decidir` | Coordinator wrote the decision, before delivering it |

```powershell
docker compose down; $env:FALHA_2PC_2 = "coordenador-antes-de-decidir"; docker compose up -d
```

`agencia/transacoes.py` shows the transactions each branch coordinates or participates in,
and checks the invariants (sum of balances, total reserved). `agencia/capturar-evidencias-sprint4.ps1`
runs the scenarios (`base`, `2pc`, `participante`, `coordenador`, `commit-apos-queda`,
`bloqueio`, `nuvem`) and captures the screenshots in `evidencias/sprint4/`.

There is no CI pipeline yet; the tests are run locally.

## Running locally

### With Docker (sprint 4)

Requires Docker Desktop. From the repository root:

```powershell
Copy-Item .env.example .env     # then set TOKEN_INTERNO (and LOCALSTACK_AUTH_TOKEN for the cloud)
docker compose up --build -d    # branches 0, 1 and 2 on http://localhost:4000..4002
docker compose --profile nuvem up --build -d   # + LocalStack (init.sh creates the AWS resources)
```

Interactive API docs (generated by FastAPI): <http://localhost:4000/docs>.

Receipt for a transfer, using the `txId` returned by `POST /transferencias`:
`http://localhost:4566/_aws/execute-api/iceibank/prod/comprovantes/<txId>`.

Transaction state: `cd agencia; python transacoes.py` (reads `TOKEN_INTERNO` from `.env`).

### Without Docker

```bash
cd agencia
python3 -m venv venv
source venv/bin/activate
pip install -r requirements.txt
```

Then, in three terminals:

```bash
cd agencia && source venv/bin/activate && AGENCIA_ID=0 python -m src.main
cd agencia && source venv/bin/activate && AGENCIA_ID=1 python -m src.main
cd agencia && source venv/bin/activate && AGENCIA_ID=2 python -m src.main
```

PowerShell equivalents, RabbitMQ setup and more options are in the
[Portuguese README](README.pt-BR.md#como-executar).

### Web client

```bash
cd frontend
npm install
npm run dev
```

Opens at <http://localhost:5173>. A selector at the top picks which branch the page talks to.

### Mobile app

See [`app_mobile/README.md`](app_mobile/README.md) (in Portuguese).

### Demo users

| User | Password | Accounts |
|------|----------|----------|
| `ana` | `senha123` | 0, 3 (branch 0) |
| `bruno` | `senha123` | 1, 4 (branch 1) |
| `carla` | `senha123` | 2, 5 (branch 2) |

These are local demo credentials. The JWT secret also has a development default in
`docker-compose.yml`; override `JWT_SEGREDO` in `.env` for anything beyond a local demo.

## Project status and limitations

- Academic project. It is not deployed and has no real users. The "cloud" is LocalStack.
- 2PC is a blocking protocol: if the coordinator stays down after participants voted YES,
  the reserved money stays locked until it comes back. This is shown on purpose
  (`evidencias/sprint4/bloqueio.png`).
- Branches share one internal token. There is no mutual TLS or per-service identity.
- State is a JSON file per branch, not a database. Transaction history grows without a
  cleanup policy.
- No CI pipeline, linter or type checker.

## License

No license file has been added yet.
