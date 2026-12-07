# ICEIBank

> **In English:** a simplified bank split across 3 independent branch servers, built over four
> sprints for the Distributed Systems course at PUC Minas. Each branch owns a partition of the
> accounts. Since sprint 4, every transfer is a distributed transaction (two-phase commit)
> coordinated by the elected leader, with durable state, crash recovery and fault-injection tests;
> the branches run as Docker containers next to a serverless receipt pipeline (SNS, SQS, Lambda,
> S3, DynamoDB, API Gateway) emulated with LocalStack. Transfers accept an `Idempotency-Key`, so a
> retried request never moves money twice. Every operation is stamped with a logical clock
> (Lamport in sprint 1, vector clocks since sprint 2), the branches elect a leader with the Bully
> algorithm, and a Flutter app keeps working offline and syncs back, rejecting stale writes by
> comparing vector clocks. Stack: Python, FastAPI, Docker, LocalStack, React + TypeScript and
> Flutter, with 40 pytest tests covering the vector clock, leader election, offline sync and 2PC.

Banco simplificado dividido em agências, usado como projeto prático da disciplina de
Sistemas Distribuídos (PUC Minas). O sistema evolui ao longo de 4 sprints no semestre,
cada um partindo do código do anterior.

| Sprint | Unidade | Tecnologia | Conceito de Sistemas Distribuídos |
|--------|---------|-----------|------------------------------------|
| 1 | U2 - Desenvolvimento Web | API REST / MVC | Relógio lógico de Lamport |
| 2 | U3 - Comunicação indireta | Mensageria / Pub-Sub | Relógio vetorial |
| 3 | U4 - Desenvolvimento Móvel | App Flutter | Consenso (eleição de líder) |
| 4 (atual) | U5 - Computação em Nuvem | Containers | Transações distribuídas (2PC/Saga) |

Respostas às questões e decisões de design de cada sprint: [`RESPOSTAS.md`](RESPOSTAS.md).

## Vídeo de apresentação (Sprint 1)

**Link:** https://drive.google.com/file/d/1Dtzv3RyZx0dm33Ogu5a_OrFzn73XzvO4/view?usp=sharing

## Vídeo de apresentação (Sprint 2)

**Link:** https://drive.google.com/file/d/1o0iDUWmXVWTNY_zbuLkg9JuUGPX5-Kyc/view?usp=sharing

## Vídeo de apresentação (Sprint 3)

**Link:** https://drive.google.com/file/d/1Nv0f63_q6d98vEIBSkjeXeH-HFnOyD9O/view?usp=sharing

Vídeo sem narração, com legendas explicando cada etapa (7,8 min).

## Vídeo de apresentação (Sprint 4)

**Link:** https://drive.google.com/file/d/1NA2F528wsA7X-YaOGcXskuA3wmIUNDBf/view?usp=drive_link

Vídeo narrado, com os prints de cada cenário: 2PC, os testes de falha, o bloqueio e a nuvem no LocalStack (6,6 min).

## Novidades do Sprint 4

- **Two-Phase Commit** em toda transferência: a líder do Bully coordena
  (`agencia/src/services/coordenador.py`) e as agências da conta de origem (DÉBITO) e de destino
  (CRÉDITO) participam (`participante.py`). Voto SIM reserva o valor e é gravado em disco antes da
  resposta; a decisão também. Reentrega periódica da decisão, consulta de quem está em dúvida e
  aborto presumido na recuperação. Fim do defeito do Sprint 2 em que o débito acontecia sem o crédito.
- **Estado durável** (`services/armazenamento.py`): contas, reservas e transações num único JSON
  por agência, gravado de forma atômica (temporário + `fsync` + `os.replace`).
- **Containers**: as 3 agências no `docker-compose.yml`, cada uma com seu volume e
  `restart: on-failure`. O RabbitMQ passou a ser opcional.
- **Rotas internas** (`/bully/*` e `/2pc/*`) exigem o cabeçalho `x-token-interno`;
  `GET /bully/lider` continua público para o app.
- **Injeção de falhas** reproduzível (`FALHA_2PC_<id>`) e `agencia/transacoes.py`, que mostra o
  estado das transações em cada agência e confere o invariante (soma dos saldos, reservas).
- **Nuvem local (LocalStack)**: a coordenadora publica o resultado no SNS; SQS → Lambda
  `gerar-comprovante` grava o comprovante no S3 e no DynamoDB; Lambda `consultar-comprovante`
  atrás do API Gateway (`GET /comprovantes/{txId}`). Funcionalidade adicional: **outbox**, para
  nenhum comprovante se perder se a nuvem estiver fora do ar ou a coordenadora cair.

```
cliente -> qualquer agencia -> lider (Bully) coordena o 2PC
                                 |  fase 1: /2pc/preparar  -> agencia do debito / do credito
                                 |  decisao gravada em disco (outbox: evento pendente junto)
                                 |  fase 2: /2pc/decidir   -> idem (reentrega ate confirmar)
                                 v (fora do caminho critico)
                          SNS -> SQS -> Lambda gerar-comprovante -> S3 + DynamoDB
cliente <- API Gateway <- Lambda consultar-comprovante <-------------------'
```

### Como executar (Sprint 4, Docker)

Pré-requisito: Docker Desktop. Na raiz do repositório:

```powershell
Copy-Item .env.example .env     # edite TOKEN_INTERNO (e, para a nuvem, LOCALSTACK_AUTH_TOKEN)
docker compose up --build -d    # agencias 0, 1 e 2 em http://localhost:4000..4002
docker compose --profile nuvem up --build -d   # + LocalStack (o init.sh cria os recursos sozinho)
```

Comprovante de uma transferência (com o `txId` devolvido por `POST /transferencias`):
`http://localhost:4566/_aws/execute-api/iceibank/prod/comprovantes/<txId>`.

Estado das transações: `cd agencia; python transacoes.py` (lê o `TOKEN_INTERNO` do `.env`).
Testes: `cd agencia; python -m pytest tests/ -v`. Prints das evidências:
`agencia/capturar-evidencias-sprint4.ps1` (cenários `base`, `2pc`, `participante`,
`coordenador`, `commit-apos-queda`, `bloqueio` e `nuvem`).

Para derrubar uma agência num ponto exato do protocolo (Parte D):

```powershell
docker compose down; $env:FALHA_2PC_2 = "coordenador-antes-de-decidir"; docker compose up -d
```

## Novidades do Sprint 3

- **Eleição de líder (Bully)** entre as 3 agências (`agencia/src/services/bully.py`): ao subir,
  cada agência inicia uma eleição; vence sempre a de maior id entre as ativas. Um heartbeat
  (3 s) verifica a líder e dispara nova eleição se ela parar de responder. A líder ainda é só
  informativa: no Sprint 4 ela vai coordenar as transações distribuídas.
- **Histórico de lideranças** reconstruído a partir dos logs (`agencia/historico_lideranca.py`).
- **Sincronização offline-first** (`POST /contas/{id}/sincronizar`): o app manda o vetor que
  conhecia da agência; se o vetor atual for diferente, a agência recusa com 409 e devolve o
  estado real da conta.
- **App Flutter** (`app_mobile/`): login, saldo, depósito, saque, transferência, painel da
  líder em tempo real com indicador de agências ativas, cache local, fila de pendentes e
  sincronização automática. Instruções em [`app_mobile/README.md`](app_mobile/README.md).

```
App Flutter ──REST──> Agencia 0 ─┐        GET /bully/lider (a cada 3 s, nas 3 agencias)
   │  SQLite: cache + fila        ├─ Bully: ELEICAO / COORDENADOR / heartbeat entre si
   └─ ao reconectar:              │
      POST /contas/{id}/sincronizar {vetorConhecido} ──> IGUAL? aplica : 409 + estado real
                      Agencia 1 ─┤
                      Agencia 2 ─┘ (maior id ativo = lider)
```

## Arquitetura (Sprint 2)

Uma agência é um serviço REST independente. O mesmo código é executado 3 vezes com
identidades diferentes (`AGENCIA_ID=0|1|2`), formando 3 agências. As contas são
**particionadas** (não replicadas) entre elas: a agência responsável por uma conta é
`id_conta % 3`.

No Sprint 2, a transferência entre agências deixou de ser uma chamada REST direta. A agência
de origem debita localmente e **publica** o crédito no RabbitMQ; a agência de destino o
**consome** de forma assíncrona, mesmo que estivesse fora do ar no momento da publicação.

```
POST /transferencias (Agencia 0)
  ├─ debito local                  TRANSFERENCIA_DEBITO   [2,0,0]
  ├─ envio (regra 2)               TRANSFERENCIA_ENVIADA  [3,0,0]
  └─ publish  iceibank.eventos  --agencia.1.creditar-->  fila-agencia-1
                                                            │
                        Agencia 1 (consumidor no mesmo event loop do FastAPI)
                        └─ recebimento (regra 3)  TRANSFERENCIA_CREDITO_REMOTO [3,2,0]

Credito que falha duas vezes  --x-dead-letter-exchange-->  iceibank.mortas -> fila-mortas
```

Toda operação é carimbada com o **relógio vetorial** (um contador por agência) e registrada
em um arquivo de eventos por agência. Comparando os vetores, o `mesclar_logs.py` separa os
pares de eventos causalmente relacionados dos comprovadamente concorrentes.

## Stack

- **Backend:** Python 3.12+ + FastAPI (escolha mantida do Sprint 1 ao Sprint 4)
- **Comunicação entre agências:** HTTP + 2PC (Sprint 4); RabbitMQ (CloudAMQP, plano Little Lemur) via `aio-pika`
- **Relógio lógico:** relógio vetorial
- **Autenticação:** JWT (HS256)
- **Frontend:** Vite + React + TypeScript
- **Estado:** desde o Sprint 4, um arquivo JSON por agência, gravado de forma atômica num volume Docker
- **Containers e nuvem:** Docker Compose; LocalStack (SNS, SQS, Lambda, S3, DynamoDB, API Gateway)

## Estrutura do repositório

```
iceibank/
├── agencia/              # servico de agencia (executado 3x com AGENCIA_ID diferente)
│   ├── requirements.txt
│   ├── .env.example          # modelo do .env com a RABBITMQ_URL (o .env fica fora do Git)
│   ├── src/
│   │   ├── main.py           # cria o app, conecta ao RabbitMQ e sobe o consumidor
│   │   ├── config.py         # particionamento, JWT e RABBITMQ_URL
│   │   ├── routes.py         # declaracao das rotas
│   │   ├── models/           # entidade Conta e schemas Pydantic (inclui MensagemCredito)
│   │   ├── controllers/      # contas e transferencias (inclui o consumidor de creditos)
│   │   ├── services/         # relogio vetorial, registro de eventos, mensageria e Bully
│   │   └── auth/             # autenticacao JWT
│   ├── tests/                # relogio vetorial, Bully e sincronizacao offline
│   ├── data/                 # logs .jsonl gerados em execucao (fora do Git)
│   ├── mesclar_logs.py       # linha do tempo causal: pares concorrentes e causais
│   ├── mensagens_mortas.py   # inspeciona e reprocessa a fila-mortas
│   ├── historico_lideranca.py # Sprint 3: linha do tempo de lideres a partir dos logs
│   ├── capturar-evidencias-sprint2.sh
│   └── capturar-evidencias-sprint3.sh
├── frontend/             # interface web que consome a API autenticada
├── app_mobile/           # Sprint 3: app Flutter (ver app_mobile/README.md)
├── evidencias/sprint1/   # prints do Sprint 1
├── evidencias/sprint2/   # prints do Sprint 2
├── evidencias/sprint3/   # prints do Sprint 3
└── RESPOSTAS.md          # respostas as questoes e justificativas de design
```

## Como executar

### 1. RabbitMQ

Crie uma instância grátis no [CloudAMQP](https://www.cloudamqp.com/) (plano **Little Lemur**,
que é RabbitMQ) e copie a **AMQP URL** do painel da instância. Grave-a em `agencia/.env`:

```bash
cd agencia
cp .env.example .env      # e edite a linha RABBITMQ_URL
```

Alternativa local: `docker run -d -p 5672:5672 -p 15672:15672 rabbitmq:3-management` e
`RABBITMQ_URL=amqp://guest:guest@localhost:5672/`.

Não é preciso criar exchange nem filas: cada agência declara a topologia inteira ao subir.

### 2. Backend - as 3 agências

```bash
cd agencia
python3 -m venv venv
source venv/bin/activate
pip install -r requirements.txt
```

Abra três terminais:

```bash
# Terminal 1
cd agencia && source venv/bin/activate && AGENCIA_ID=0 python -m src.main
# Terminal 2
cd agencia && source venv/bin/activate && AGENCIA_ID=1 python -m src.main
# Terminal 3
cd agencia && source venv/bin/activate && AGENCIA_ID=2 python -m src.main
```

Cada agência mostra `ouvindo na porta 400X` e `consumindo a fila fila-agencia-X`. Se precisar
de portas exclusivas (máquina compartilhada de laboratório), defina `OFFSET` com os dois
últimos dígitos da matrícula: `OFFSET=42 AGENCIA_ID=0 python -m src.main`.

Documentação interativa da API (gerada pelo FastAPI): <http://localhost:4000/docs>

#### No Windows (PowerShell)

```powershell
cd agencia
python -m venv venv
.\venv\Scripts\pip install -r requirements.txt
```

Três terminais do PowerShell, um por agência:

```powershell
cd agencia; $env:AGENCIA_ID=0; .\venv\Scripts\python -m src.main
```

```powershell
cd agencia; $env:AGENCIA_ID=1; .\venv\Scripts\python -m src.main
```

```powershell
cd agencia; $env:AGENCIA_ID=2; .\venv\Scripts\python -m src.main
```

No PowerShell, prefira `127.0.0.1` a `localhost` nas consultas: no Windows, `localhost` tenta
o IPv6 primeiro e cada chamada demora ~2 s a mais (por isso as agências também se chamam
por `127.0.0.1`; ver `HOST_AGENCIAS` em `config.py`).

### 3. Frontend

```bash
cd frontend
npm install
npm run dev
```

Abre em <http://localhost:5173>. O seletor "porta de entrada" no topo escolhe com qual
das 3 agências a tela vai falar.

### Usuários de teste

| Usuário | Senha | Contas | Agência de cada conta |
|---------|-------|--------|------------------------|
| `ana`   | `senha123` | 0, 3 | Agência 0, Agência 0 |
| `bruno` | `senha123` | 1, 4 | Agência 1, Agência 1 |
| `carla` | `senha123` | 2, 5 | Agência 2, Agência 2 |

### Linha do tempo causal

Depois de gerar operações, lista os eventos das 3 agências, os pares concorrentes e o par
causal envio -> crédito de cada transferência:

```bash
cd agencia && python mesclar_logs.py          # ate 20 pares concorrentes
cd agencia && python mesclar_logs.py --todos  # todos
```

### Fila de mensagens mortas (funcionalidade adicional)

```bash
cd agencia && python mensagens_mortas.py                # lista, sem remover
cd agencia && python mensagens_mortas.py --reprocessar  # devolve para a fila de origem
```

### Eleição de líder (Sprint 3)

Com as 3 agências no ar, consulte quem cada uma considera líder:

```powershell
Invoke-RestMethod http://127.0.0.1:4000/bully/lider
Invoke-RestMethod http://127.0.0.1:4001/bully/lider
Invoke-RestMethod http://127.0.0.1:4002/bully/lider
```

O heartbeat e o timeout são configuráveis por variável de ambiente (padrão 3000 ms e 1000 ms):

```powershell
$env:BULLY_INTERVALO_MS=2000; $env:BULLY_TIMEOUT_MS=800; $env:AGENCIA_ID=0; .\venv\Scripts\python -m src.main
```

Histórico de lideranças reconstruído dos logs (apague `data/*.jsonl` antes de uma demo limpa):

```bash
cd agencia && python historico_lideranca.py
cd agencia && python historico_lideranca.py --so-lideres
```

### App Flutter (Sprint 3)

Ver [`app_mobile/README.md`](app_mobile/README.md).

### Testes

Relógio vetorial, algoritmo de Bully (3 agências simuladas em memória) e endpoint de
sincronização:

```bash
cd agencia && python -m pytest tests/ -v
```

### Evidências automáticas (macOS)

`agencia/capturar-evidencias-sprint2.sh` sobe as agências, executa o cenário e tira o print
da tela inteira em `evidencias/sprint2/`, com a data visível:

```bash
cd agencia && source venv/bin/activate
./capturar-evidencias-sprint2.sh resiliencia      # resiliencia-fila.png
./capturar-evidencias-sprint2.sh linha-do-tempo   # linha-do-tempo-causal.png
./capturar-evidencias-sprint2.sh dead-letter      # funcionalidade-adicional.png
```

### Evidências automáticas do Sprint 3 (Windows)

`agencia/capturar-evidencias-sprint3.ps1` faz o mesmo no Windows para os 4 prints de backend
(os do app são feitos no emulador). Maximize a janela do PowerShell antes:

```powershell
cd agencia
powershell -ExecutionPolicy Bypass -File .\capturar-evidencias-sprint3.ps1 eleicao     # eleicao-inicial.png
powershell -ExecutionPolicy Bypass -File .\capturar-evidencias-sprint3.ps1 failover    # failover.png
powershell -ExecutionPolicy Bypass -File .\capturar-evidencias-sprint3.ps1 historico   # historico-lideranca.png
powershell -ExecutionPolicy Bypass -File .\capturar-evidencias-sprint3.ps1 conflito    # conflito-sincronizacao.png
```

No macOS, `agencia/capturar-evidencias-sprint3.sh` tem os mesmos cenários.

`agencia/demonstracao.sh` e `agencia/capturar-evidencias.sh` são os roteiros do Sprint 1 e
foram mantidos como histórico (ainda usam a rota `creditar-remoto`, que não existe mais).

## Endpoints

| Método | Rota | Proteção | Descrição |
|--------|------|----------|-----------|
| POST | `/auth/login` | pública | Autentica e devolve o JWT |
| POST | `/contas` | token de usuário | Cria conta (recusa conta de outra agência) |
| GET | `/contas/{id}` | token de usuário | Consulta saldo |
| POST | `/contas/{id}/depositar` | token de usuário | Depósito |
| POST | `/contas/{id}/sacar` | token de usuário | Saque |
| POST | `/transferencias` | token de usuário | Local, ou publicação no RabbitMQ se o destino for outra agência. Aceita `Idempotency-Key` |
| GET | `/status` | pública | Identidade da agência, relógio vetorial atual e contas sob sua guarda |
| POST | `/contas/{id}/sincronizar` | token de usuário | Sprint 3: aplica operação feita offline (`DEPOSITO`, `SAQUE`, `TRANSFERENCIA`) se `vetorConhecido` == vetor atual; senão 409. Aceita `Idempotency-Key` |
| POST | `/bully/eleicao` | entre agências | Sprint 3: mensagem de eleição (`origemId`, `vetorEnvio`); o 200 é o "OK" |
| POST | `/bully/coordenador` | entre agências | Sprint 3: anúncio da nova líder (`liderId`, `vetorEnvio`) |
| GET | `/bully/lider` | pública | Sprint 3: `{idAgencia, liderAtual}`; usada pelo heartbeat e pelo app |

`GET /contas/{id}` passou a devolver também `vetorAtual` (o vetor da agência no momento da
leitura), que o app guarda para a sincronização offline.

A rota interna `/contas/{id}/creditar-remoto` do Sprint 1 foi removida: o crédito remoto
agora chega pela fila.

## Limitações conhecidas (intencionais neste sprint)

- **Resposta 200 = publicada, não creditada.** O crédito entre agências é aplicado de forma
  assíncrona; a origem não recebe confirmação.
- **Estado em memória.** Se a agência de destino reiniciar, as contas somem; a mensagem chega
  mas não encontra a conta. Com a dead-letter, o crédito fica na `fila-mortas` para ser
  reprocessado, mas o débito na origem não é desfeito automaticamente. Garantir atomicidade
  entre as agências e o objetivo do Sprint 4 (2PC ou Saga).
