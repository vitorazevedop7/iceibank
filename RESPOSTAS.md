# ICEIBank - Respostas e decisoes de design

Disciplina de Sistemas Distribuidos - PUC Minas
Backend em Python + FastAPI | Frontend em Vite + React + TypeScript | App mobile em Flutter

- [Sprint 4 - Transacoes distribuidas (2PC), containers e nuvem local](#sprint-4---transacoes-distribuidas-2pc-containers-e-nuvem-local)
- [Sprint 3 - Consenso (Bully), app Flutter e offline-first](#sprint-3---consenso-bully-app-flutter-e-offline-first)
- [Sprint 2 - Mensageria (Publish/Subscribe) e relogio vetorial](#sprint-2---mensageria-publishsubscribe-e-relogio-vetorial)
- [Sprint 1 - API REST/MVC e relogio de Lamport](#sprint-1---api-restmvc-e-relogio-de-lamport)

---

# Sprint 4 - Transacoes distribuidas (2PC), containers e nuvem local

Evidencias em `evidencias/sprint4/`. Os prints sao gerados por
`agencia/capturar-evidencias-sprint4.ps1` (Windows + Docker Desktop), um cenario por vez, com a
tela inteira e o `Get-Date` no topo. Os trechos de log abaixo vem das execucoes dos cenarios com
`docker compose` (06/12/2026).

| Print | O que mostra | Cenario do script |
|-------|--------------|-------------------|
| `compose-up.png` | `docker compose ps` com as 3 agencias e a lider eleita | `base` |
| `persistencia-volume.png` | conta criada, `docker compose restart agencia-0`, saldo preservado | `base` |
| `token-interno-401.png` | `/2pc/*` e `/bully/eleicao` sem token (ou com token errado): 401; com token: 200 | `base` |
| `2pc-commit.png` | transferencia 0 -> 1 pedida a Agencia 0 e coordenada pela 2, com as duas fases no log | `2pc` |
| `2pc-abort.png` | saldo insuficiente e conta de destino inexistente: 422, saldos intactos | `2pc` |
| `transacoes-js.png` | saida do `transacoes.py` | `2pc` |
| `falha-participante.png` | cenario 2 (secao 8.2) | `participante` |
| `falha-coordenador.png` | cenario 3 (secao 8.3) | `coordenador` |
| `falha-coordenador-apos-decidir.png` | cenario 4 (secao 8.4) | `commit-apos-queda` |
| `bloqueio.png` / `bloqueio-resolvido.png` | cenario 5 (secao 8.5), antes e depois de o coordenador voltar | `bloqueio` |
| `localstack-saude.png` | `/_localstack/health` e os recursos criados pelo `init.sh` | `nuvem` |
| `comprovante-s3-dynamo.png` | comprovantes (COMMIT e ABORT) no S3 e no DynamoDB | `nuvem` |
| `api-comprovante.png` | `GET /comprovantes/{txId}` pelo API Gateway: 200 e 404 | `nuvem` |
| `nuvem-fora-do-ar.png` | transferencia concluida com o LocalStack parado (`NUVEM_PUBLICACAO_FALHOU`) | `nuvem` |
| `outbox-comprovante.png` | funcionalidade adicional: o comprovante aparece quando a nuvem volta | `nuvem` |

## Adaptacao do roteiro para Python

O roteiro traz o codigo em Node.js; o backend continua em Python + FastAPI. Equivalencias:

| Roteiro (Node) | Aqui (Python) |
|---|---|
| `armazenamento.js` (`fsync` + `rename`) | `services/armazenamento.py` (`os.fsync` + `os.replace`) |
| `participante.js`, `coordenador.js` | `services/participante.py`, `services/coordenador.py` (classes) |
| `falhas.js` (`process.exit(1)`) | `services/falhas.py` (`os._exit(1)`) |
| middleware `autenticacaoInterna.js` | dependencia FastAPI `auth/interna.py` |
| `clienteInterno.js` (axios) | `httpx.AsyncClient` com o cabecalho `x-token-interno` |
| `protocoloController.js` | `controllers/protocolo_controller.py` (+ rotas do Bully em `routes.py`) |
| `transacoes.js` | `agencia/transacoes.py` |
| `eventosNuvem.js` (SDK v3) | `services/eventos_nuvem.py` (boto3, numa thread) |
| Lambda `index.mjs` | `serverless/gerar-comprovante/handler.py` (Python 3.12) |

Concorrencia: o roteiro alerta que, em Python com threads, `preparar`, `decidir` e `salvar`
precisam de lock. Aqui nao ha threads disputando o estado: tudo roda num unico event loop
(o mesmo modelo desde o Sprint 1), e os trechos que verificam o saldo, reservam e gravam nao tem
nenhum `await` no meio. Duas transferencias simultaneas da mesma conta nunca intercalam entre a
checagem do disponivel e a reserva (teste `test_reserva_impede_gastar_o_mesmo_saldo_duas_vezes`).

Rotas e JSON foram mantidos iguais aos do roteiro (`/2pc/preparar`, `/2pc/decidir`,
`/2pc/status/{txId}`, `/2pc/coordenar`, `/2pc/transacoes`, cabecalho `x-token-interno`). Duas
diferencas de contrato, de proposito, para nao quebrar os clientes dos sprints anteriores:
- o 422 do ABORT segue o formato de erro do projeto, `{"detail": {"erro": ..., "txId", "resultado",
  "motivos"}}`: o frontend e o app ja mostram `detail.erro`;
- o saque com saldo insuficiente continua respondendo 400 (como desde o Sprint 1), agora
  comparando com o saldo **disponivel**.

---

## Parte A - Persistencia, containers e rotas internas (secao 5.10)

### 1. Por que gravar num temporario e renomear, em vez de sobrescrever o arquivo direto?

Porque sobrescrever nao e atomico. `open(..., "w")` primeiro trunca o arquivo para zero bytes e so
depois escreve; se a agencia cair no meio, sobra no disco um arquivo vazio ou um JSON cortado no
meio (`{"contas": [{"id": 0, "sal`). Na volta, `json.load` falha e a agencia nao sobe - ou, pior,
um parser tolerante leria metade das contas. Perder o arquivo inteiro seria perder as promessas
do 2PC (reservas e votos SIM).

Com o temporario: escrevo `estado-agencia-0.json.tmp`, faco `fsync` (garante que os bytes sairam
do cache do sistema operacional para o disco) e so entao `os.replace` para o nome definitivo. O
`replace` e atomico no mesmo sistema de arquivos: quem ler o arquivo ve o estado antigo inteiro
ou o novo inteiro, nunca uma mistura. Se a queda for antes do `replace`, sobra so um `.tmp`
orfao, que a proxima gravacao sobrescreve.

### 2. Sem o volume: o que acontece com as contas? E com um participante no meio de um 2PC?

O estado vive em `/dados` dentro do container. Sem volume, `/dados` e parte da camada gravavel do
container, que `docker compose down` apaga. No `up` seguinte, o container e novo e as contas
somem (o `restart` simples preserva, porque reaproveita o mesmo container; o `down` + `up`, nao).

Num participante que votou SIM, o disco guarda a **promessa**: a participacao `PREPARADO` e o
`reservado` da conta. Perdendo o disco, ele esquece que prometeu. Consequencias:
- se o coordenador decidir COMMIT (todos votaram SIM), o `decidir` chega a um participante que
  nao conhece a transacao: responde "transacao desconhecida" e o credito/debito nunca e aplicado.
  O coordenador fica reentregando para sempre, e o outro participante ja aplicou a parte dele -
  dinheiro criado ou destruido, exatamente o que o 2PC deveria impedir;
- entre o voto e a decisao, o dinheiro deixou de estar reservado, entao um saque poderia gastar
  o valor que ja foi prometido.

O protocolo assume que "votar SIM" e uma promessa duravel. Um participante que perde o disco viola
essa hipotese: para o 2PC, ele nao "caiu e voltou"; ele virou outro participante.

### 3. O relogio vetorial nao e persistido. Isso pode violar a causalidade registrada nos logs?

Pode, e isso apareceu nos testes. No cenario 2 (Parte D), a Agencia 0 registrou o voto e caiu:

```
agencia-0-1  | [Vetor [9, 8, 21]] 2PC_VOTO_SIM {'txId': '257ab3aa-...', ...}
agencia-0-1  | [FALHA INJETADA] participante-apos-votar: derrubando a agencia 0 agora
agencia-0-1  | [Vetor [1, 0, 0]] 2PC_RESOLVIDA_POR_CONSULTA {'txId': '257ab3aa-...', 'decisao': 'ABORT'}
```

`2PC_RESOLVIDA_POR_CONSULTA` aconteceu **depois** do voto (e por causa dele), mas o vetor dele,
`[1, 0, 0]`, e menor que `[9, 8, 21]` em todas as posicoes. O `mesclar_logs.py` concluiria que a
resolucao aconteceu-antes do voto - causalidade invertida. Pior ainda: a posicao 0 volta a
contar 1, 2, 3..., e o mesmo vetor pode carimbar dois eventos diferentes (um antes e outro depois
da queda). O cenario 3 mostrou o mesmo na coordenadora: `2PC_ABORTO_PRESUMIDO` saiu com
`[0, 0, 1]`, depois de ela ter enviado mensagens com vetores bem maiores.

Correcao simples: gravar o vetor junto com o estado duravel (que ja e gravado a cada mudanca de
saldo) e, ao subir, recarrega-lo e fazer um incremento. Mais barato ainda: ao subir, ler a ultima
linha do proprio `eventos-agencia-X.jsonl` (que esta no mesmo volume) e continuar dali. Em ambos os
casos o vetor nunca anda para tras, desde que o vetor esteja em disco antes de qualquer mensagem
com aquele vetor sair.

### 4. Limites do token interno compartilhado. O que seria mais robusto?

- **Um segredo para todos**: qualquer agencia pode fingir ser qualquer outra. A Agencia 0 pode
  mandar `/2pc/decidir` COMMIT em nome da lider, ou anunciar-se coordenadora. O token autentica
  "alguem do clube", nao "qual agencia".
- **Vazou, acabou**: um unico vazamento (log, `.env` versionado por engano, print) compromete as 3
  agencias, e trocar o segredo exige reiniciar todas juntas.
- **Trafega em texto puro**: sem TLS, qualquer um na rede ve o cabecalho e o reaproveita (replay).
  Tambem nao ha expiracao nem protecao contra repeticao de mensagens.
- **Nao protege conteudo**: o corpo (`valor`, `idConta`) pode ser alterado no caminho.

Mais robusto, em camadas: (1) **rede privada** - as rotas internas so acessiveis dentro da rede do
compose/VPC, sem publicar `/2pc/*` para fora (hoje a porta da agencia e a mesma para cliente e
agencia; separar em duas portas ja ajudaria); (2) **TLS mutuo**, em que cada agencia tem seu
certificado: a outra ponta sabe exatamente qual agencia esta falando e o trafego e cifrado;
(3) **assinatura por mensagem** (HMAC com chave por par de agencias, com timestamp/nonce) para
integridade e anti-replay; (4) segredos num cofre (Secrets Manager, Vault) com rotacao.

---

## Parte B - Participante do 2PC (secao 6.6)

### 1. Por que gravar a promessa em disco antes de responder SIM?

Porque o SIM e um compromisso que precisa sobreviver a uma queda. Se a ordem fosse "responde SIM,
depois grava", uma queda entre as duas etapas deixaria o coordenador acreditando num SIM que o
participante nao lembra. O coordenador decide COMMIT; ao voltar, o participante nao tem a
participacao nem a reserva. O `decidir` chega e ele responde "transacao desconhecida" (o credito
ou debito dele nunca acontece), enquanto o outro participante aplica a sua parte. E se, no
intervalo, a conta tiver sido usada em outro saque, nem o saldo existe mais para honrar o
debito. Gravando antes, o pior caso e o do cenario 2: o participante prometeu e caiu antes de
responder; o coordenador conta isso como NAO e aborta, e o participante, ao voltar, descobre o
ABORT consultando - nada se perde.

### 2. O que significa a operacao ser idempotente aqui? Por que a rede a torna obrigatoria?

Aplicar a mesma mensagem duas vezes tem o mesmo efeito que aplicar uma. No `preparar`, uma pergunta
repetida devolve o mesmo voto sem reservar de novo (a chave `txId:tipo` ja existe); no `decidir`, so
participacoes ainda `PREPARADO` sao aplicadas, entao um segundo COMMIT nao debita duas vezes. Isso e
testado em `test_decisao_repetida_e_idempotente`.

E obrigatoria porque, na rede, "sem resposta" nao significa "nao aconteceu". O coordenador manda
`decidir`, o participante aplica, e a resposta se perde (ou estoura o timeout): o coordenador nao
tem como saber se chegou, entao a unica estrategia segura e reenviar - e a reentrega periodica faz
exatamente isso. Foi o que aconteceu no cenario 1: a coordenadora reenviou o ABORT para a Agencia 1
ate ela voltar e confirmar. Alem disso, o mesmo participante recebe a decisao por dois caminhos: a
reentrega do coordenador e a propria consulta (`resolver_em_duvida`). Sem idempotencia, cada
reenvio moveria dinheiro de novo.

### 3. Por que, depois de votar SIM, o participante nao pode abortar sozinho por timeout?

Porque ele nao sabe o que o coordenador decidiu. Se todos votaram SIM, o coordenador pode ja ter
gravado COMMIT e entregue ao outro participante, que creditou o destino. Se este participante
abortasse por conta propria e liberasse a reserva, o destino teria recebido um dinheiro que nunca
saiu da origem. Ao votar SIM, ele abriu mao do direito de decidir: so o coordenador sabe o
resultado. A recusa de abortar e o que garante a atomicidade (todos COMMIT ou todos ABORT) - e e
tambem a causa do bloqueio do cenario 5. (Antes de votar, ele pode abortar a vontade: basta votar
NAO.)

### 4. Por que reservar na fase 1 em vez de debitar? E sem a reserva?

Debitar na fase 1 seria aplicar o efeito antes da decisao. Se a transacao abortasse, seria preciso
"desfazer" um debito que outras operacoes ja poderiam ter visto (o saldo exibido, um extrato) -
isso e compensacao (Saga), nao 2PC. A reserva mantem o dinheiro na conta (`saldo`) mas o tira do
`disponivel`: nada e aplicado, so prometido; o ABORT apenas libera a reserva.

Sem reserva, com R$ 1.000 na conta, duas transferencias simultaneas de R$ 700 seriam preparadas:
cada uma verifica `saldo >= 700`, ambas votam SIM, ambas recebem COMMIT e a conta termina em
-R$ 400. Com a reserva, a segunda ve `disponivel = 300` e vota NAO
(`test_reserva_impede_gastar_o_mesmo_saldo_duas_vezes`). O mesmo vale para um saque durante a
transacao: no cenario 5, com R$ 100 reservados, o saque do saldo total foi recusado.

---

## Parte C - Coordenador (secao 7.4)

### 1. Por que gravar a decisao antes de comunica-la? E na ordem inversa?

Gravar e o "ponto sem volta": a partir dali, qualquer versao do coordenador (inclusive a que
reinicia) sabe a decisao. Na ordem inversa - comunica COMMIT, depois grava - uma queda no meio
deixa um participante que ja aplicou o COMMIT e um coordenador que, ao voltar, nao tem decisao
gravada para essa transacao. A recuperacao (aborto presumido) decidiria ABORT e entregaria ABORT
ao outro participante: um aplicou COMMIT e o outro ABORT. O debito aconteceu e o credito nao (ou o
contrario), exatamente a inconsistencia que o 2PC existe para evitar.

### 2. Por que o aborto presumido e seguro na fase 1, mas presumir COMMIT nao seria?

Uma transacao ainda `PREPARANDO` no disco do coordenador nunca teve decisao gravada, e a decisao so
e enviada depois de gravada. Logo, **nenhum** participante pode ter recebido COMMIT; no maximo, eles
votaram e estao com reservas. ABORT so libera reservas: e sempre aplicavel, por qualquer
participante, em qualquer estado.

Presumir COMMIT nao e seguro porque a fase 1 pode nao ter terminado: um participante pode ter
votado NAO (saldo insuficiente, conta inexistente) ou nem ter recebido o `preparar`. COMMIT exige
que todos tenham prometido, e o coordenador que caiu nao sabe disso (os votos estavam na memoria).
Um participante sem promessa recebendo COMMIT nao tem o que aplicar - e o outro aplicaria sua
parte sozinho.

### 3. A mesma agencia pode ser coordenadora e participante. Isso causa problema?

Nao para o protocolo. Os papeis sao independentes: o coordenador fala com o participante da propria
agencia pelo mesmo caminho HTTP (`/2pc/preparar` para a propria URL), e o estado de cada papel fica
separado no arquivo (`coordenacoes` e `participacoes`). Como tudo e gravado no mesmo arquivo de
forma atomica, a agencia nao fica num estado em que lembra o voto mas esqueceu a coordenacao.

O caso "a mesma agencia participa duas vezes" (contas 0 e 3, ambas da Agencia 0) e resolvido pela
chave `txId:tipo`: sao duas participacoes distintas, DEBITO e CREDITO, e o `decidir` aplica as duas
numa unica gravacao (`test_mesma_agencia_participa_duas_vezes`).

Um efeito colateral: se a lider cai, ela leva junto o coordenador **e** um participante. Os
cenarios 3 e 4 mostram que a recuperacao cobre isso, porque os dois papeis voltam do mesmo disco.
O custo e de disponibilidade, nao de correcao. Tambem e importante que a agencia consiga atender a
propria requisicao enquanto espera por ela: aqui funciona porque o FastAPI e assincrono (um
servidor sincrono de uma thread travaria esperando a si mesmo).

### 4. Comparado ao Sprint 2: que garantia o 2PC da? Que custo introduz?

**Garantia - atomicidade:** debito e credito acontecem os dois ou nenhum. No Sprint 2 a origem
debitava e so depois publicava o credito; com a conta de destino inexistente, o debito ficava e o
credito ia para a fila de mortas: o dinheiro sumia da conta da pessoa. Agora, a transferencia
para uma conta inexistente e abortada antes de qualquer efeito: 422 com
`"Conta 99 nao encontrada ..."` e o saldo da origem inalterado, com `reservado 0`.

**Custos:**
- **Latencia**: no Sprint 2, a resposta saia logo apos o publish. Agora sao 2 idas e voltas
  (preparar + decidir) para cada participante, mais o encaminhamento ate a lider e varias gravacoes
  com `fsync` - e a resposta so sai depois da fase 2.
- **Disponibilidade**: o Sprint 2 aceitava uma transferencia com a agencia de destino fora do ar (o
  credito esperava na fila). Agora, com qualquer participante fora, a transferencia e abortada
  (cenario 1); sem lider, nao ha transferencia (503); e com o coordenador fora no momento errado, o
  dinheiro fica bloqueado (cenario 5).
- **Acoplamento**: as agencias envolvidas precisam estar vivas ao mesmo tempo, contra o "fire and
  forget" da mensageria.

---

## Parte D - Testes de falha (secoes 8.1 a 8.6)

Invariante verificado em todos: soma dos saldos das contas igual antes e depois, e total reservado
zero depois que tudo se acalma (conferido com o `transacoes.py`, que soma os saldos e as reservas
das 3 agencias). Em todos os cenarios, a lider inicial era a Agencia 2. Os ids de transacao
aparecem abreviados.

Os cenarios foram executados duas vezes: a primeira, a mao, durante o desenvolvimento (os trechos
de log abaixo, com soma 1800); a segunda, pelo script de captura, que gerou os prints (soma 2050,
porque o script parte de outro saldo inicial). O comportamento foi o mesmo nas duas.

### Cenario 1 - participante fora do ar na fase 1

**Fiz:** `docker compose stop agencia-1` e transferi 100 da conta 0 para a conta 1.
**Esperava:** ABORT por timeout, reserva do debito liberada.
**Observei:** 422 com o motivo `"Agencia 1 nao respondeu a tempo."` e
`"pendentesDeConfirmacao":[1]`. A conta 0 ficou com o saldo intacto e `reservado 0`. Depois do
`docker compose start agencia-1`, a coordenadora reentregou o ABORT ate ela confirmar
(`2PC_DECISAO_ENVIADA ... 'para': 1, 'decisao': 'ABORT'` repetido, depois `2PC_CONCLUIDA`).
**Invariante:** soma igual antes e depois, reservado 0. Respeitado.

### Cenario 2 - participante cai depois de votar (`participante-apos-votar`)

**Fiz:** `FALHA_2PC_0=participante-apos-votar` e transferi 50 da conta 0 para a 1. A Agencia 0
grava a promessa (reserva de 50) e cai antes de responder.
**Esperava:** o coordenador conta como NAO e aborta; a Agencia 0 volta em duvida, consulta e
libera a reserva.
**Observei:** 422 (`"Agencia 0 nao respondeu a tempo."`). O Docker reiniciou a Agencia 0
(`restart: on-failure`), ela leu a promessa do disco e resolveu por consulta:

```
agencia-0-1  | [Vetor [9, 8, 21]] 2PC_VOTO_SIM {'txId': '257ab3aa-...', 'operacao': {'tipo': 'DEBITO', 'idConta': 0, 'valor': 50.0}}
agencia-0-1  | [FALHA INJETADA] participante-apos-votar: derrubando a agencia 0 agora
agencia-0-1  | [Vetor [1, 0, 0]] 2PC_RESOLVIDA_POR_CONSULTA {'txId': '257ab3aa-...', 'decisao': 'ABORT'}
```

Repeti com a falha no participante do credito: mesmo resultado.
**Invariante:** saldo da conta 0 inalterado, reservado 0, soma igual. Respeitado. (O vetor
`[1, 0, 0]` depois da queda e o problema da Pergunta 3 da Parte A.)

### Cenario 3 - coordenador cai antes de decidir (`coordenador-antes-de-decidir`)

**Fiz:** `FALHA_2PC_2=coordenador-antes-de-decidir` e transferi 100 da conta 0 para a 1 pela
Agencia 0.
**Esperava:** participantes com SIM e em duvida (dinheiro reservado); a lider volta, presume ABORT,
participantes consultam e liberam.
**Observei:** o cliente recebeu 503 (a conexao com a lider caiu). Logo depois, a conta 0 estava com
`reservado 100`. A lider voltou em poucos segundos, executou `recuperar()` antes de aceitar
requisicoes (`2PC_ABORTO_PRESUMIDO` com vetor `[0, 0, 1]`) e reassumiu a lideranca. Os dois
participantes registraram `2PC_BLOQUEADA_AGUARDANDO_COORDENADOR` e, em seguida,
`2PC_RESOLVIDA_POR_CONSULTA` com `ABORT`.
**Invariante:** soma igual, reservado 0. Respeitado.

### Cenario 4 - coordenador cai depois de decidir COMMIT (`coordenador-apos-decidir`)

**Fiz:** `FALHA_2PC_2=coordenador-apos-decidir` e transferi 100 da conta 0 para a 1.
**Esperava:** o COMMIT gravado sobrevive; na volta, a lider o entrega e a transferencia se
completa, mesmo com o cliente tendo recebido erro.
**Observei:** exatamente isso. Resposta ao cliente: **503**. Logo depois: conta 0 com
`saldo 900, reservado 100` e conta 1 com `600`. Depois que a lider voltou e reentregou o COMMIT:
conta 0 com `800` e conta 1 com `700`.
**Invariante:** soma igual, reservado 0. Respeitado. Ponto de atencao: **o cliente recebeu erro,
mas a transferencia aconteceu** (Pergunta 3 abaixo).

### Cenario 5 - o bloqueio do 2PC

**Fiz:** igual ao cenario 3, mas com `docker update --restart=no` na Agencia 2 antes da
transferencia, para ela cair e nao voltar sozinha (mais confiavel do que correr para dar
`docker compose stop` antes do reinicio automatico).
**Esperava:** participantes bloqueados, reserva presa, saque do valor reservado recusado; ao
subir o coordenador, o bloqueio termina.
**Observei:** a Agencia 2 ficou `Exited (1)`. A conta 0 ficou com `saldo 800, reservado 100,
disponivel 700`, e o saque de 800 foi recusado com `"Saldo insuficiente. Disponivel: 700.0 ..."`.
O `transacoes.py` mostrou as duas participacoes `PREPARADO <- EM DUVIDA` e a Agencia 2 fora do ar;
os participantes registraram `2PC_BLOQUEADA_AGUARDANDO_COORDENADOR {'coordenador': 2}`.

Enquanto isso, o Bully elegeu a Agencia 1, e uma **nova** transferencia de 50 (0 -> 1) foi
coordenada por ela com sucesso (200, `"coordenador": 1`): o sistema continua funcionando para o
dinheiro que nao esta em duvida, mas os 100 reservados seguem presos. Depois de
`docker compose start agencia-2`, ela presumiu ABORT, os participantes resolveram por consulta e
a reserva foi liberada.
**Invariante:** durante o bloqueio a soma nao pode ser conferida (uma agencia fora do ar), mas
nenhum saldo mudou indevidamente; depois, soma igual e reservado 0. Respeitado. O saque foi
recusado com 400, e nao 422 como no roteiro: e o codigo que o saque usa desde o Sprint 1.

### Algo que nao se comportou como o esperado: o Bully nao convergia com a lider fora

Na primeira execucao do cenario 5, durante o bloqueio, a Agencia 0 dizia que a lider era a 0 e a
Agencia 1 dizia que era a 1 - dois lideres ao mesmo tempo. Investigando:
- a Agencia 1 vencia a eleicao, mas o anuncio `/bully/coordenador` para a Agencia 0 falhava com
  `ConnectTimeout`, embora a Agencia 0 estivesse no ar;
- a causa: em containers, a busca DNS pelo nome de uma agencia **parada** (`agencia-2`) nao
  falha na hora - a resposta leva ~4 s. O httpx resolve nomes em threads do executor padrao do
  asyncio, e a thread continua presa depois que a requisicao desiste pelo timeout de 1 s. Com o
  heartbeat, as eleicoes repetidas, a consulta dos participantes em duvida e a reentrega, todos
  batendo na agencia parada, o pool esgotava e ate a busca de `agencia-0` ficava na fila,
  estourando o timeout.

Isso nao aparecia no Sprint 3 porque, em `127.0.0.1`, uma agencia parada recusa a conexao na hora.
Correcao (commit `fix(docker)`): `dns_opt: timeout:1, attempts:1` no compose (a busca falha em
~1 s) e um executor de 64 threads na agencia. Depois disso o failover converge para a Agencia 1 em
poucos segundos, e o cenario 5 foi refeito. Tambem passei a fazer uma agencia rejeitar o anuncio de
uma lider com id menor que o seu (ela inicia uma eleicao), para que dois lideres nao convivam.

### Perguntas - Parte D (secao 8.7)

#### 1. No cenario 2, o coordenador decidiu ABORT, mas o participante tinha votado SIM em disco. Por que nao ha inconsistencia?

Porque o SIM e uma promessa de **aceitar** o que o coordenador decidir, nao uma decisao. Votar
SIM so diz "consigo fazer COMMIT, se mandarem"; o participante continua obrigado a aplicar
qualquer das duas. O coordenador nunca recebeu o SIM e, pela regra, timeout conta como NAO: decidiu
ABORT e gravou. A decisao gravada no coordenador e a unica verdade. O participante, ao voltar,
encontra a participacao `PREPARADO` no disco, sabe que esta em duvida e pergunta
(`GET /2pc/status/{txId}`); a resposta ABORT libera a reserva. Mesmo que ele nao perguntasse, a
reentrega do coordenador entregaria o ABORT. A inconsistencia so existiria se ele decidisse
sozinho.

#### 2. No cenario 5, o dinheiro preso e falha de safety ou de liveness?

De **liveness** (progresso). Safety e "nada de ruim acontece": nenhuma agencia aplicou COMMIT
enquanto outra aplicou ABORT, nenhum dinheiro foi criado ou destruido, o saque que gastaria o valor
prometido foi recusado. Tudo isso continuou valendo durante o bloqueio. O que falhou foi "algo de
bom acaba acontecendo": a transacao nao terminou enquanto o coordenador estava fora, e os 100
ficaram indisponiveis. E uma escolha consciente do 2PC: diante da duvida, ele prefere travar
(preservar safety) a arriscar uma decisao errada. Quando o coordenador voltou, o progresso foi
retomado sem nenhuma correcao manual.

#### 3. No cenario 4, o cliente recebeu erro, mas a transferencia se completou. Isso e aceitavel num banco?

Do ponto de vista do dinheiro, sim: o estado final e correto e atomico. Do ponto de vista do
cliente, so e aceitavel se ele tiver como descobrir o resultado real - senao, vendo "erro", ele
repete a transferencia e paga duas vezes. Um 503 aqui significa "resultado desconhecido", nao
"falhou".

O que a API pode oferecer:
- **identificador da transacao antes do resultado**: o cliente gera o `txId` (ou um
  `Idempotency-Key`) antes de enviar; ao receber erro, consulta o resultado por esse id em vez de
  repetir. O `Idempotency-Key` ja existe desde o Sprint 1; o passo seguinte e o coordenador usar
  essa chave como `txId`, para que um reenvio caia na mesma transacao;
- **comprovante consultavel por txId**: e o que a Parte F entrega - `GET /comprovantes/{txId}` no
  API Gateway devolve COMMIT ou ABORT. Para cobrir o cenario 4, o cliente precisa conhecer o txId
  mesmo quando a resposta se perde, o que reforca o item anterior;
- uma rota `GET /transferencias/{txId}` nas agencias, que pergunta o status a lider (o mesmo
  `/2pc/status` usado pelos participantes em duvida).

#### 4. Se a lider cair e o Bully eleger outra, quem resolve as transacoes em andamento da antiga?

Ninguem alem da propria lider antiga, quando voltar. O codigo deste roteiro **nao** cobre a
transferencia dessa responsabilidade: o estado da coordenacao (votos, decisao) esta so no disco da
lider antiga, e cada participacao grava o id do **seu** coordenador, que e para quem ela pergunta -
nao para a lider atual. Isso apareceu no cenario 5: a Agencia 1 virou lider e coordenou
transferencias novas normalmente, mas os participantes continuaram aguardando a Agencia 2.

A nova lider tambem nao poderia simplesmente presumir ABORT por conta propria: se a antiga ja
tinha gravado COMMIT e entregue a um participante (cenario 4), abortar no outro quebraria a
atomicidade. Faltaria: (1) **replicar o log do coordenador** (decisoes) entre as agencias antes de
comunicar a decisao, para a nova lider saber o que foi decidido - na pratica, um log replicado por
consenso (Raft/Paxos); ou (2) um **protocolo de terminacao cooperativo**: a nova lider pergunta a
todos os participantes da transacao; se algum ja recebeu a decisao, ela e repassada; se algum votou
NAO ou nem preparou, aborta-se com seguranca. So quando todos votaram SIM e nenhum sabe a decisao e
que ainda e preciso esperar a lider antiga - o bloqueio que so o 3PC ou o consenso eliminam.

---

## Parte E - Observabilidade (secao 9.3)

O `transacoes.py` (versao Python do `transacoes.js`) consulta `GET /2pc/transacoes` nas 3 agencias.
Por padrao, mostra so o que esta em andamento (coordenacoes `PREPARANDO`/`DECIDIDA` e participacoes
`PREPARADO`, marcadas como `<- EM DUVIDA`) e resume as concluidas numa contagem; `--todas` lista
tudo. No fim, soma saldos e reservas das 3 agencias para conferir o invariante.

```powershell
cd agencia
python transacoes.py --todas
```

Depois de uma transferencia bem-sucedida (0 -> 1): a Agencia 2 aparece como coordenador com
`estado=CONCLUIDA decisao=COMMIT`; a Agencia 0 como participante `DEBITO conta 0` e a Agencia 1 como
participante `CREDITO conta 1`, ambas `COMMITADO`. Durante o bloqueio, os participantes aparecem
`PREPARADO <- EM DUVIDA` e o coordenador "fora do ar".

### 1. O estado das transacoes so cresce. E um problema? Que politica de limpeza?

Sim. Aqui o arquivo inteiro e reescrito a cada mudanca, entao o custo de cada gravacao cresce com o
historico: depois de milhoes de transferencias, cada `fsync` gravaria gigabytes. A memoria tambem
cresce sem limite.

Politica proposta:
- **Participante**: pode esquecer uma participacao `COMMITADO`/`ABORTADO` depois de aplicada - ela
  nao tem mais efeito pendente. Convem manter por um tempo (ex.: 24 h) para continuar respondendo a
  reentregas atrasadas de forma idempotente. Uma participacao `PREPARADO` **nunca** pode ser apagada.
- **Coordenador**: pode apagar uma coordenacao `CONCLUIDA` (todos confirmaram). O cuidado vem do
  aborto presumido: se um participante perguntar por uma transacao apagada, a resposta sera
  "desconhecida -> ABORT". So e seguro apagar quando nenhum participante pode mais perguntar, ou
  seja, quando todos ja confirmaram a decisao - por isso o estado `DECIDIDA` nunca e limpo. Para
  COMMIT isso e essencial: apagar um COMMIT antes de todos confirmarem faria um participante
  atrasado ouvir ABORT.
- Com o outbox, a coordenacao tambem so pode sair depois de `eventoPublicado`.
- Num sistema real: log append-only com compactacao/checkpoint, em vez de reescrever o arquivo.

### 2. Em que situacao o vetor ajuda a entender uma falha do 2PC que o horario de parede nao ajudaria?

Ao juntar os logs das 3 agencias para entender "quem soube o que, antes de que". No cenario 2, o
`2PC_VOTO_SIM` da Agencia 0 tem `[9, 8, 21]`: o 21 na posicao da Agencia 2 diz que esse voto **ja
sabia** do `PREPARAR` enviado pela coordenadora. Um `2PC_RESOLVIDA_POR_CONSULTA` com a posicao 2
maior ou igual a do vetor da decisao prova que a resposta recebida veio depois da decisao; dois
eventos com vetores incomparaveis provam que nenhum influenciou o outro (por exemplo, os votos das
Agencias 0 e 1 na mesma transacao). O horario de parede nao da essas garantias: os relogios das
maquinas podem divergir, e timestamps de maquinas diferentes podem empatar ou se inverter. Ao
investigar uma inconsistencia, a pergunta e justamente "o participante aplicou COMMIT depois de a
decisao existir?", e so a relacao aconteceu-antes responde isso.

O cenario 2 mostra o outro lado: como o vetor reinicia em zero, depois de uma queda ele deixa de
ser confiavel (Pergunta 3 da Parte A).

---

## Parte F - Nuvem local com LocalStack (secoes 10.6 e 10.7)

Implementacao:
- `agencia/src/services/eventos_nuvem.py`: publica `{txId, resultado, idOrigem, idDestino, valor,
  coordenador, decididaEm}` no topico SNS, com boto3 numa thread (`asyncio.to_thread`), timeout de
  2 s e sem retentativas do SDK. Falha so gera `NUVEM_PUBLICACAO_FALHOU`; a resposta ao cliente nao
  espera a publicacao;
- `serverless/gerar-comprovante/handler.py` (Python): S3 `comprovantes/{txId}.json` + item no
  DynamoDB com `attribute_not_exists(txId)`; devolve `batchItemFailures`;
- `serverless/consultar-comprovante/handler.py` (Python), a segunda funcao: le o indice no
  DynamoDB (404 se nao existir) e o comprovante completo no S3; exposta pelo API Gateway em
  `GET /comprovantes/{txId}` (integracao `AWS_PROXY`). Com a tag `_custom_id_` o id da API e
  sempre `iceibank`, entao a URL e fixa:
  `http://localhost:4566/_aws/execute-api/iceibank/prod/comprovantes/{txId}`;
- `localstack/init.sh`: montado em `/etc/localstack/init/ready.d`, roda sozinho toda vez que o
  LocalStack fica pronto (ele nao guarda estado entre reinicios). Ele mesmo empacota as funcoes
  (`zipfile` do Python dentro do container), entao o passo `Compress-Archive` do roteiro nao e
  necessario. E idempotente (se a funcao ja existe, nao faz nada).

Para subir: definir `LOCALSTACK_AUTH_TOKEN` e `SNS_TOPIC_ARN` no `.env` (ver `.env.example`) e
rodar `docker compose --profile nuvem up -d`. A imagem atual do LocalStack exige o token de
autenticacao; sem ele o container encerra com "License activation failed".

Execucao no LocalStack (06/12/2026, plano Hobby): o `init.sh` criou todos os recursos sozinho e,
depois de uma transferencia com COMMIT (0 -> 1, R$ 100) e de uma com ABORT (conta 99), os dois
comprovantes apareceram no S3 (`comprovantes/<txId>.json`) cerca de 2 s depois da decisao e
responderam pela API:

```
GET .../prod/comprovantes/c056d281-...  -> 200 {"resultado": "COMMIT", "valor": 100.0, "coordenador": 2, ...}
GET .../prod/comprovantes/0265d56c-...  -> 200 {"resultado": "ABORT", "idDestino": 99, ...}
GET .../prod/comprovantes/nao-existe    -> 404 {"erro": "Comprovante da transacao nao-existe nao encontrado."}
```

Antes disso, as duas Lambdas tambem foram testadas fora do LocalStack, com S3/DynamoDB emulados em
memoria (moto): lote com uma mensagem valida, uma invalida e uma no envelope do SNS ->
`batchItemFailures` so com a invalida; a mesma mensagem processada de novo -> sem erro e sem item
duplicado.

Com `SNS_TOPIC_ARN` definido e o LocalStack parado (`docker compose stop localstack`), a
transferencia concluiu normalmente (200, `COMMIT`) e a coordenadora registrou
`NUVEM_PUBLICACAO_FALHOU {'erro': 'EndpointConnectionError'}`. A nuvem esta fora do caminho critico.

Cenarios da Parte D com a nuvem ativa (item 10 da secao 10.6): na rodada que gerou os prints, o
LocalStack e o `SNS_TOPIC_ARN` estavam ativos durante todos os cenarios. O comportamento e o
invariante foram os mesmos, e cada transacao gerou seu comprovante depois da decisao, inclusive as
abortadas pelas quedas: no `comprovante-s3-dynamo.png` aparecem os ABORT `5dcd1c82-...` (cenario
2, participante caiu depois de votar), `3c4955d0-...` (cenario 3, aborto presumido) e
`5c204eb2-...` (cenario 5, bloqueio), alem do COMMIT `70792796-...` do cenario 4, publicado pela
coordenadora depois de voltar.

**Algo que nao se comportou como o esperado.** No primeiro teste do outbox, o evento foi
republicado (`NUVEM_EVENTO_PUBLICADO {'viaOutbox': True}`, `sns.Publish => 200`), mas o comprovante
nunca apareceu. Os logs do LocalStack mostraram a ordem: `CreateTopic` as 01:37:27.0, o `Publish`
do outbox as 27.4 e o `Subscribe` da fila so as 31.9. O `init.sh` criava o topico primeiro e a
inscricao alguns comandos depois; nesse intervalo o SNS aceitou um evento sem nenhum assinante e o
descartou - e, como o Publish respondeu 200, o outbox marcou o evento como publicado. Correcao
(commit `fix(nuvem)`): o topico e a inscricao passaram a ser os **ultimos** recursos criados, numa
unica execucao Python (5 ms entre os dois), e a verificacao de idempotencia do script passou a
olhar o topico. Refeito o teste, o comprovante apareceu (abaixo). A licao vale para a AWS real
tambem: "o broker aceitou" nao significa "alguem vai consumir".

**O comprovante daquela transferencia existe quando o LocalStack volta?** Pelo roteiro original,
nao: a publicacao era uma tentativa unica, e o LocalStack ainda volta vazio. Aqui, sim, por causa
da funcionalidade adicional (outbox): o evento ficou marcado como pendente no disco da coordenadora
e e republicado a cada 5 s ate o SNS confirmar. Na execucao, com o LocalStack parado durante a
transferencia `5b20f4fa-...` (R$ 20):

```
01:40:58  agencia-2  NUVEM_PUBLICACAO_FALHOU {'txId': '5b20f4fa-...', 'erro': 'EndpointConnectionError'}
01:41:42  localstack sns.Publish => 404 (NotFound)        <- LocalStack de volta, init.sh ainda criando
01:41:48  localstack sns.CreateTopic => 200
01:41:49  localstack sns.Subscribe => 200
01:41:52  agencia-2  NUVEM_EVENTO_PUBLICADO {'txId': '5b20f4fa-...', 'viaOutbox': True}
GET .../prod/comprovantes/5b20f4fa-... -> 200 {"resultado": "COMMIT", "valor": 20.0, "emitidoEm": "...01:41:54..."}
```

Ou seja: quando o LocalStack volta e o `init.sh` recria os
recursos, o comprovante e gerado (print `outbox-comprovante.png`).

### 1. Onde a idempotencia da Lambda e garantida? Cenario concreto de mensagem repetida.

Em dois lugares de `gerar-comprovante/handler.py`: a chave do objeto no S3 e o proprio txId
(`comprovantes/{txId}.json`), entao gravar de novo sobrescreve o mesmo comprovante em vez de criar
outro; e o `put_item` no DynamoDB tem `ConditionExpression="attribute_not_exists(txId)"` - a
segunda gravacao falha com `ConditionalCheckFailedException`, que e tratada como sucesso.

Cenarios concretos de duplicata, todos possiveis aqui:
- a Lambda grava no S3 e no DynamoDB, mas estoura o timeout (ou o container da Lambda morre) antes
  de devolver: a mensagem nunca e apagada da fila e volta a ficar visivel depois do visibility
  timeout, sendo entregue de novo;
- do lado do produtor: com o outbox, se a coordenadora cair depois de o SNS aceitar o evento e antes
  de gravar `eventoPublicado = true`, ela publica de novo ao voltar - o mesmo txId chega duas vezes
  por design;
- SNS e SQS padrao sao "pelo menos uma vez": a propria infraestrutura pode entregar duas vezes.

### 2. Por que `batchItemFailures` em vez de lancar excecao?

Lancar excecao diz ao servico "o lote inteiro falhou": todas as mensagens voltam para a fila,
inclusive as que ja foram processadas com sucesso. Elas seriam reprocessadas (custo e duplicatas,
que so nao causam dano porque a funcao e idempotente) e, se uma mensagem for permanentemente
invalida, ela derruba o lote toda vez: as boas que vierem junto com ela ficam presas na fila. Com
`batchItemFailures` (e `ReportBatchItemFailures` no event source mapping), so os ids listados
voltam; as demais sao removidas. Combinado com uma dead-letter queue, a mensagem venenosa iria para
la depois de N tentativas, sem atrapalhar as outras.

### 3. Se a coordenadora cair entre gravar a decisao e publicar, o comprovante nunca e gerado. E aceitavel? Outbox.

Para uma notificacao "melhor esforco", talvez; para um comprovante bancario, nao: a transferencia
aconteceu e o cliente nao consegue prova-la, justamente no caso (queda) em que mais precisaria
(Pergunta 3 da Parte D). E o problema classico de "dual write": gravar no disco e publicar no SNS
sao duas escritas em sistemas diferentes, sem transacao entre elas.

O padrao outbox resolve transformando as duas escritas em uma: o evento a publicar e gravado **na
mesma transacao local** que a mudanca de estado (a "caixa de saida"), e um processo separado le a
caixa e publica, marcando como enviado so depois da confirmacao. Foi a funcionalidade adicional
deste sprint (secao abaixo): o campo `eventoPublicado: false` e gravado junto com a decisao, no
mesmo `salvar()` atomico. Se a coordenadora cair depois de decidir, o evento pendente esta no
disco; ao voltar, o laco do outbox o publica. O que o outbox nao garante e "exatamente uma vez":
entre publicar e marcar pode haver queda, e o evento sai de novo - por isso o consumidor (Lambda)
precisa ser idempotente.

### 4. Containers (coordenacao) x serverless (comprovante). Por que o 2PC seria ma ideia numa funcao serverless?

| | Containers (agencias) | Serverless (comprovante) |
|---|---|---|
| Escala | manual ou por regra; capacidade paga mesmo ociosa | automatica, por evento, ate zero |
| Custo | por hora ligada | por invocacao e duracao; quase zero com pouco trafego |
| Estado | processo de vida longa, disco (volume), memoria entre requisicoes | sem estado entre invocacoes; tudo vai para S3/DynamoDB |
| Latencia de partida | sobe uma vez; requisicoes rapidas | cold start na primeira invocacao |
| Controle | rede, portas, processos em segundo plano | so o handler; tempo maximo por execucao |

O comprovante combina com serverless: e acionado por evento, sem estado proprio, idempotente, pode
atrasar alguns segundos e tem trafego irregular. A coordenacao combina com container: precisa de
memoria e disco que sobrevivam entre requisicoes, de tarefas em segundo plano (reentrega, consulta
de duvidas, heartbeat do Bully, outbox) e de identidade estavel (a lider e "a Agencia 2", com URL
propria).

O 2PC numa funcao serverless quebra quase todas as suas hipoteses: o participante precisa lembrar
a promessa entre a fase 1 e a 2 (a funcao nao tem disco duravel nem garantia de ser a mesma
instancia); o coordenador precisa existir depois da decisao para reentregar e responder
`/2pc/status` (a funcao termina ao devolver a resposta e tem tempo maximo de execucao); a
recuperacao "ao subir" nao existe; e o 2PC segura reservas enquanto espera, o que combinado com
cold starts e limites de concorrencia aumenta a janela de bloqueio. Daria para externalizar todo o
estado num banco (DynamoDB) e usar uma maquina de estados (Step Functions) - mas ai ja se esta
reconstruindo um coordenador, e o caminho natural na nuvem passa a ser Saga.

### 5. Um aspecto em que a AWS real pode se comportar diferente do LocalStack

- **Permissoes (IAM)**: o LocalStack, por padrao, nao aplica as politicas. O papel `lambda-role` do
  `init.sh` nao concede nenhuma permissao de S3, DynamoDB ou SQS, e mesmo assim tudo funciona no
  emulador. Na AWS real, a Lambda falharia com `AccessDenied` no `put_object`, o event source
  mapping nao conseguiria ler a fila, e o SNS nao entregaria na SQS sem uma *queue policy*
  permitindo o topico. So se descobre isso implantando de verdade.
- **Limites e latencia**: cold starts, limite de concorrencia por conta, throttling do DynamoDB e
  latencia entre servicos sao diferentes (e muito mais variaveis) do que num container local.
- **Custos**: no LocalStack o outbox republicando a cada 5 s e de graca; na AWS, um laco desses
  contra um topico com erro de permissao vira cobranca e ruido de log.
- **Nomes globais**: nomes de bucket sao globais na AWS (`iceibank-comprovantes` pode ja existir em
  outra conta), e a URL do API Gateway nao e fixa como a do `_custom_id_` do LocalStack.

---

## Funcionalidade adicional - padrao outbox para os comprovantes (secao 2.1)

### O que ela faz

Garante que nenhum evento de comprovante se perca, mesmo se a coordenadora cair entre decidir e
publicar, ou se a nuvem estiver fora do ar no momento da decisao:
1. Ao gravar a decisao, o coordenador grava junto, no mesmo `salvar()` atomico, o campo
   `eventoPublicado: false` na coordenacao (`coordenador.py`, metodo `_decidir`). Isso vale
   tambem para o aborto presumido da recuperacao.
2. Logo depois, tenta publicar em segundo plano (fora do caminho critico, como no roteiro).
3. So quando o SNS confirma, marca `eventoPublicado: true` e grava.
4. Um laco do coordenador (`_laco_outbox`, a cada `INTERVALO_OUTBOX_MS`, padrao 5 s) republica
   tudo que estiver pendente. Ele so roda com `SNS_TOPIC_ARN` definido.
5. Para nao inundar o log enquanto a nuvem esta fora, a falha e registrada so na primeira tentativa
   de cada transacao; o sucesso de um reenvio aparece como `NUVEM_EVENTO_PUBLICADO {'viaOutbox': True}`.

Entrega "pelo menos uma vez": se a agencia cair entre publicar e marcar, o evento sai de novo; a
Lambda `gerar-comprovante` e idempotente por txId, entao o resultado e o mesmo. Teste:
`test_outbox_publica_o_que_ficou_pendente` (nuvem fora -> pendente sobrevive ao reinicio ->
nuvem volta -> publicado uma vez).

### Por que escolhi implementa-la

Porque fecha o buraco que o proprio roteiro aponta (Pergunta 3 da Parte F) e porque e o mesmo
problema de fundo do sprint: duas escritas que precisam acontecer juntas, em sistemas diferentes.
O 2PC resolve isso para o debito e o credito; o outbox resolve para "decidir" e "notificar", sem
colocar a nuvem no caminho critico. Tambem melhora a resposta do cenario 4 da Parte D: o cliente
que recebeu 503 tem a garantia de que o comprovante do seu txId vai existir.

### Evidencia

`evidencias/sprint4/outbox-comprovante.png` (cenario `nuvem` do script): transferencia com o
LocalStack parado (`NUVEM_PUBLICACAO_FALHOU`), `docker compose start localstack`, e o comprovante
daquele txId respondendo 200 na API depois que o outbox o republicou.

De apoio (nao conta como a funcionalidade adicional): os prazos do 2PC sao configuraveis por
variavel de ambiente (`TIMEOUT_2PC_MS`, `INTERVALO_REENTREGA_MS`, `INTERVALO_RESOLUCAO_MS`).

---

## Decisoes de design do Sprint 4

### Toda transferencia passa pelo 2PC, inclusive dentro da mesma agencia

Mesmo com origem e destino na mesma agencia, a lider coordena e a agencia participa duas vezes
(chave `txId:tipo`). Um unico caminho e mais facil de testar e de recuperar do que dois.

### Recuperacao antes de aceitar requisicoes

`recuperar()` roda no `lifespan` do FastAPI antes do `yield`, ou seja, antes de o uvicorn aceitar a
primeira conexao: nenhum participante consegue perguntar o status de uma transacao que a
coordenadora ainda nao resolveu.

### `os._exit(1)` na injecao de falhas

`sys.exit` levanta uma excecao que o FastAPI capturaria e transformaria em resposta 500 - nao seria
uma queda. `os._exit` encerra o processo sem responder, sem `finally`, como uma queda de verdade. A
falha injetada acontece uma unica vez (um marcador no volume impede que ela se repita a cada
reinicio).

### RabbitMQ opcional

Com o 2PC, o credito entre agencias deixou de passar pelo RabbitMQ. O consumidor e a dead-letter
queue do Sprint 2 continuam no codigo e sobem se `RABBITMQ_URL` estiver definida (para escoar
creditos antigos que ainda estejam na fila); sem ela, a agencia sobe normalmente.

### Saldo da origem na resposta

O frontend web usa `saldoOrigem` na resposta da transferencia. Como a agencia que recebe o pedido
pode nao ser a dona da conta, o participante do debito devolve as contas afetadas na resposta do
`decidir`, e o coordenador repassa esse saldo no resumo.

---

## Regressao dos sprints anteriores

| Verificacao | Resultado |
|---|---|
| Testes (`python -m pytest tests/`) | 40 passaram (inclui 10 novos do 2PC) |
| Login JWT e `GET /contas/0` sem token | ok / 401 (rotas publicas continuam com JWT) |
| `GET /bully/lider` sem token | 200 (continua publica para o app) |
| Eleicao inicial com as 3 agencias subindo juntas no compose | todas convergem para a Agencia 2 |
| Failover com a lider parada | as Agencias 0 e 1 elegem a 1 (depois da correcao de DNS) |
| Sincronizacao offline de transferencia (`POST /contas/{id}/sincronizar`) | agora passa pelo 2PC; teste adaptado |
| Frontend web (`tsc --noEmit`) | compila; mensagem de transferencia atualizada para o 2PC |

Contrato com os clientes: a resposta de `POST /transferencias` manteve `mensagem`, `escopo`,
`agenciaDestino`, `saldoOrigem` e `timestampVetorial`, e ganhou `txId`, `resultado`, `coordenador`,
`motivos` e `pendentesDeConfirmacao`. O ABORT chega como 422 com `detail.erro`, que o app Flutter e
o frontend ja exibem como mensagem de erro; o 503 cai no mesmo tratamento. `GET /contas/{id}` ganhou
`reservado` e `disponivel`, campos que os clientes ignoram.

---

## Declaracao de uso de IA (Sprint 4)

Usei o Claude (Anthropic), no Claude Code, como assistente neste sprint, a partir do roteiro do
Sprint 4. Ele implementou a persistencia atomica, a containerizacao (Dockerfile e
`docker-compose.yml`), a protecao das rotas internas, o participante e o coordenador do 2PC, a
injecao de falhas, o `transacoes.py`, as duas funcoes Lambda, o `localstack/init.sh` e a
funcionalidade adicional (outbox); escreveu os testes automatizados e o script de captura de
evidencias; e redigiu a primeira versao destas respostas.

Os cenarios de falha da Parte D e o fluxo da nuvem foram executados de verdade, na minha maquina,
com Docker Desktop e com a minha conta (plano Hobby) do LocalStack; os trechos de log citados acima
vem dessas execucoes. Dois problemas apareceram so nessas execucoes e foram investigados e
corrigidos a partir dos logs: o esgotamento das threads de DNS que impedia o Bully de convergir
(Parte D) e a corrida entre a criacao do topico SNS e a inscricao da fila (Parte F). As decisoes
de onde trabalhar no repositorio, de usar o plano Hobby e de manter commits pequenos foram minhas.

O video de apresentacao tambem foi feito com o Claude: ele escreveu o roteiro, que eu li e gravei,
tirou os prints e montou o video com a minha narracao.

---

# Sprint 3 - Consenso (Bully), app Flutter e offline-first

Evidencias em `evidencias/sprint3/`. Os 4 prints de backend sao gerados por
`agencia/capturar-evidencias-sprint3.ps1` (Windows; ha uma versao `.sh` para macOS). Os do app
foram feitos no emulador Android (Pixel 6, Android 15, build release do app), com a tela inteira
capturada: emulador a esquerda e, a direita, um terminal com `Get-Date` e o `/bully/lider` de cada
agencia atualizando a cada segundo. Os prints com duas metades mostram o antes e o depois.

| Print | O que mostra |
|-------|--------------|
| `eleicao-inicial.png` | as 3 agencias subindo juntas e convergindo para a Agencia 2 |
| `failover.png` | Agencia 2 derrubada; as Agencias 0 e 1 elegem a 1 sozinhas |
| `historico-lideranca.png` | saida do `historico_lideranca.py`: lider inicial -> queda -> nova lider -> volta da 2 |
| `conflito-sincronizacao.png` | `POST /contas/0/sincronizar` com vetor antigo: 409 com o estado real; nova tentativa aplicada |
| `app-lider-atual.png` | painel do app com a lider e as 3 agencias ativas |
| `app-failover.png` | painel do app trocando de lider sozinho depois da queda |
| `app-offline.png` | modo aviao: deposito na fila, saldo provisorio |
| `app-sincronizacao.png` | conexao de volta: fila sincronizada sem toque |
| `app-conflito.png` (extra) | tarefa 10.2.5: saque offline + deposito pela API; ao reconectar, 409 e dialogo com o saldo real |
| `app-falso-conflito-eleicao.png` (extra) | 409 causado so pelas eleicoes do Bully (ver 9.6.2) |

---

## Parte A - Mensagens de eleicao e coordenador (secao 5.5)

### 1. Por que o Bully elege o maior ID, e nao o menor? Inverter a regra daria outro resultado correto?

A regra "maior id vence" e uma convencao, nao uma propriedade necessaria. O que o algoritmo
precisa e de uma **ordem total** entre os processos, conhecida por todos, para que todos cheguem
a mesma resposta sem votar: dado o conjunto de processos vivos, existe exatamente um "maior".
O nome *Bully* (valentao) vem disso: o processo mais forte (maior id) sempre se impoe aos mais
fracos que tentaram se eleger.

Invertendo a regra (menor id vence; a eleicao vai para os ids menores), o resultado seria outro
(a Agencia 0 em vez da 2), mas continuaria correto: as tres continuariam convergindo para uma
unica lider. No codigo, bastaria trocar `a["id"] > self.id_agencia` por `<` em
`_agencias_com_id_maior` e o teste de contestacao em `receber_coordenador`. Na pratica, o id
costuma refletir algo util (maquina mais nova, mais capacidade), por isso "maior vence" e o mais
comum.

### 2. Mais de uma agencia declarou `TORNOU_LIDER` na subida. Bug ou comportamento esperado?

Comportamento esperado. Na subida simultanea, a ordem em que os processos ficam prontos nao e
controlada: se a Agencia 0 termina de subir e pergunta as Agencias 1 e 2 antes de elas estarem
ouvindo a porta, as duas parecem "fora do ar" (conexao recusada dentro do timeout), e a 0 se
declara lider legitimamente com a informacao que tinha. Quando a 2 sobe, ela inicia a propria
eleicao, nao encontra ninguem maior, se declara lider e anuncia - e a 0 aceita.

No que eu observei (subida simultanea das 3 no Windows, em 15/11/2026), quem declarou
`TORNOU_LIDER` **varias vezes** foi a propria Agencia 2: tres vezes em ~80 ms. A 0 e a 1 nao
chegaram a se declarar lideres, porque a 2 ja estava ouvindo quando elas perguntaram. Cada
eleicao recebida de uma agencia menor (`ELEICAO_RECEBIDA de 1`, depois `de 0`) fez a 2 iniciar
outra eleicao propria e se reanunciar, e por isso a 0 e a 1 receberam `LIDER_ANUNCIADO` da 2 tres
vezes cada. O caso de uma agencia menor se eleger aparece quando ela sobe antes das maiores
(coberto em `test_agencia_menor_sozinha_se_elege` e `test_maior_que_sobe_depois_contesta_a_lideranca`).
Em nenhum dos casos e bug: o algoritmo aceita declaracoes provisorias e converge para o maior id.

Observei tambem um problema real que quase virou bug: no Windows, chamar `localhost` faz cada
conexao nova tentar o IPv6 (`::1`) primeiro, onde o uvicorn nao escuta, e so cair no IPv4 depois
de ~2,2 s - mais que o timeout de 1 s do Bully. Uma agencia viva pareceria morta numa eleicao.
Por isso as agencias passaram a se chamar por `127.0.0.1` (`HOST_AGENCIAS` em `config.py`).

Para garantir a convergencia mesmo nessa corrida, acrescentei uma regra que o codigo de exemplo
do roteiro nao tinha: se uma agencia recebe `COORDENADOR` de alguem com id **menor** que o dela,
ela contesta iniciando a propria eleicao (`receber_coordenador` em `services/bully.py`). E a
regra original do Garcia-Molina; sem ela, se o anuncio da 0 chegasse a 2 *depois* de a 2 ter
terminado a propria eleicao, a 2 aceitaria a 0 como lider e o sistema ficaria com uma lider
errada ate a 0 cair. O teste `test_anuncio_de_lider_menor_e_contestado` cobre esse caso.

Outra diferenca: as rotas respondem 200 e disparam a eleicao propria **em segundo plano**
(`asyncio.create_task`). Se a rota esperasse a eleicao inteira, a resposta poderia demorar mais
que o timeout de quem perguntou, e ele se declararia lider por engano.

### 3. `/bully/eleicao` nao tem autenticacao. E um problema de seguranca real aqui?

Neste projeto, o risco pratico e baixo; num sistema real, seria um problema serio.

Baixo aqui porque: (a) a lider ainda e **so informativa** - nenhuma operacao bancaria depende
dela, entao forjar uma eleicao no maximo muda o que aparece no painel; (b) o algoritmo e
"autocorretivo" para eleicoes falsas: uma eleicao forjada so faz as agencias reelegerem quem ja
deveria ganhar (o maior id ativo).

Mas ha ataques que funcionam: um `POST /bully/coordenador` com `liderId` falso faz uma agencia
adotar uma lider inexistente (ate o heartbeat perceber, 3 s depois), e um envio em loop provoca
eleicoes sem parar (negacao de servico barata) e enche o log. No Sprint 4, quando a lider passar
a coordenar o 2PC, um coordenador forjado poderia decidir commit/abort de transacoes. A protecao
seria a mesma discutida no Sprint 1 para a chamada interna: autenticar as agencias entre si (um
token de servico assinado com chave propria, ou mTLS) e nao expor as rotas `/bully/*` fora da
rede interna. A `/bully/lider` pode continuar publica (so leitura), porque o app usa.

---

## Parte B - Heartbeat e failover (secao 6.4)

### 1. Heartbeat de 100 ms ou de 60 s: qual o trade-off?

O tempo de deteccao de uma queda e de ate `intervalo + timeout` (com 3 s e 1 s, ate ~4 s, mais
a eleicao).

- **100 ms**: detecta a queda quase na hora, mas cada agencia faz 10 requisicoes por segundo
  so para perguntar "voce esta viva?" - com n agencias, ~10n req/s de trafego que nao faz nada
  de util. Pior: com um intervalo menor que o timeout (1 s), varias verificacoes se acumulam, e
  qualquer pausa curta da lider (coleta de lixo, CPU ocupada, um pico de rede) ja vira "lider
  caiu", disparando eleicoes desnecessarias (falsos positivos) e trocas de lider em cascata.
- **60 s**: trafego desprezivel, mas o sistema pode ficar ate um minuto achando que tem uma
  lider que ja morreu. No Sprint 4, isso seria um minuto sem coordenador de transacoes.

Os 3 s padrao sao um meio-termo razoavel para uma demonstracao. Como funcionalidade de apoio,
deixei os dois valores configuraveis por ambiente (`BULLY_INTERVALO_MS`, `BULLY_TIMEOUT_MS`),
para experimentar sem mexer no codigo.

### 2. A agencia que volta "toma" a lideranca de volta. Isso e desejavel?

Pelo algoritmo, sim: o Bully define que a lider e o maior id ativo, entao a volta da 2 sempre
provoca uma nova troca. Na pratica, isso nem sempre e desejavel: a lideranca muda duas vezes
(2 -> 1 na queda, 1 -> 2 na volta) quando bastaria uma. Se a troca acontecer no meio de uma
operacao coordenada pela lider (no Sprint 4, um 2PC na fase de votacao), a lider antiga perde o
papel com a transacao pela metade, e a nova nao sabe em que pe ela estava: participantes ficam
bloqueados esperando um commit/abort que a lider antiga nao vai mais mandar. Pior ainda se a 2
estiver "piscando" (cai e volta repetidamente): cada volta e uma troca.

Sistemas reais evitam isso de algumas formas: nao deixar a lider ser destituida enquanto esta
viva (como no Raft, em que um no que volta entra como seguidor), usar um numero de mandato
(*epoch*/*term*) para que mensagens da lider antiga sejam ignoradas, e terminar ou repassar as
operacoes em andamento antes de transferir a lideranca.

### 3. Rede lenta, mas agencia viva: o que acontece se a resposta passar de 1 s?

A agencia lenta e tratada como morta. Dois efeitos:

- No **heartbeat**, uma agencia pode concluir que a lider caiu (`LIDER_NAO_RESPONDEU`) e iniciar
  uma eleicao, mesmo com a lider viva.
- Na **eleicao**, se a 2 demorar mais de 1 s para responder a eleicao da 1, a 1 conclui que
  ninguem maior respondeu e se declara lider. Logo depois a 2 (viva) tambem conduz a propria
  eleicao e se declara lider. Por um intervalo ha **duas lideres** - o *split brain* - ate que o
  anuncio da 2 chegue a 1 (a regra de contestacao do item 5.5.2 faz o sistema voltar ao maior
  id, mas so depois).

E a limitacao fundamental de detectores de falha baseados em timeout num sistema assincrono:
nao da para distinguir "morto" de "lento" (resultado de FLP). Um timeout maior reduz os falsos
positivos e aumenta o tempo de deteccao. Em producao isso se combate com timeout adaptativo,
varias tentativas antes de declarar a falha e, principalmente, com *epochs*/quorum para que duas
lideres nao consigam agir ao mesmo tempo.

---

## Parte C - Observando a eleicao (secao 7.3)

### 1. Quantas vezes a lideranca mudou de maos na subida? Isso tem custo?

Na minha execucao (subida -> queda da 2 -> volta da 2), o resumo do `historico_lideranca.py`
mostrou 5 declaracoes `TORNOU_LIDER` e 2 trocas de lideranca. Na subida em si, a lideranca **nao
mudou de maos**: as tres primeiras declaracoes foram todas da Agencia 2 (marcadas como
"reafirmada"), em ~80 ms. As 2 trocas vieram depois, do failover (2 -> 1) e da volta da 2
(1 -> 2). Ainda assim, so a subida gerou 8 eleicoes iniciadas, 4 recebidas e 9 anuncios para
chegar a uma unica resposta.

Mesmo sem afetar o resultado final, a tempestade tem custo: cada eleicao custa O(n^2) mensagens
no pior caso (cada agencia pergunta a todas as maiores, e cada uma que responde inicia a propria
eleicao e anuncia para todas), cada mensagem e uma requisicao HTTP e um evento no relogio
vetorial, e uma agencia que se declarou lider por engano so descobre que nao e depois que o
anuncio da maior chega. Com 3 agencias isso e desprezivel; com dezenas, a subida simultanea vira
uma rajada de requisicoes e um periodo em que agencias diferentes acham que lideres diferentes
estao no comando. Um efeito colateral especifico deste projeto: como as mensagens do Bully
passam pelo relogio vetorial, cada eleicao avanca o vetor das agencias - e isso conta como
"mudanca" para a sincronizacao offline da Parte E (ver 9.6.2).

---

## Parte D - App Flutter (secao 8.3)

### 1. Com que frequencia o app consulta `/bully/lider`? Qual trade-off?

A cada **3 s** (`Intervalos.lideranca` em `app_mobile/lib/config.dart`), com timeout de 1,5 s por
agencia. Escolhi o mesmo valor do heartbeat das agencias porque consultar mais rapido nao
mostraria a troca antes: as proprias agencias so descobrem a queda da lider no proximo heartbeat
(ate ~4 s). Consultar mais devagar (30 s) pouparia bateria, mas o painel ficaria visivelmente
atrasado em relacao ao que acontece. No `app-failover.png`, a Agencia 2 caiu as 12:55:09 e o
painel ja mostrava a Agencia 1 as 12:55:14: cerca de 5 s, somando heartbeat, eleicao e o proximo
ciclo de consulta do app.

Para limitar o custo no celular:
- o polling **para quando o app vai para segundo plano** (`didChangeAppLifecycleState`) e volta
  com uma consulta imediata ao retomar - ninguem olha o painel com a tela apagada;
- as tres consultas de cada ciclo vao em paralelo e cada resposta tem poucos bytes;
- uma consulta nao comeca se a anterior ainda nao terminou.

Um sistema real trocaria o polling por *push* (WebSocket ou notificacao enviada pela lider ao
ser eleita), que e o ideal para bateria; nao fiz isso por estar fora do escopo do sprint.

### 2. Duas agencias respondem lideres diferentes durante a transicao. Como o app se comporta?

O app consulta as 3 agencias a cada ciclo e mostra a resposta da **agencia preferida** (a ultima
que respondeu; se ela nao responder, a proxima na ordem). As outras respostas aparecem nos chips
"Agencia X - ve lider: Y". Quando as agencias online discordam, o painel mostra o aviso "As
agencias ainda discordam sobre a lider: transicao em andamento". Ha tambem um caso que o app
detecta sozinho: a lider informada nao responde ao proprio `/bully/lider` (ela caiu, e as outras
ainda nao perceberam) - o painel avisa "A Agencia 2 nao responde... nova eleicao no proximo
heartbeat".

Nao e um problema real neste sprint: a divergencia dura no maximo um heartbeat mais uma eleicao
(alguns segundos), e o proprio Bully converge; a proxima consulta ja mostra o valor novo. O app
so exibe a lider, nao toma decisao com base nela. Se no Sprint 4 o app precisasse mandar algo
para a lider, ai sim valeria exigir maioria (2 de 3 concordando) ou um numero de mandato antes
de confiar na resposta.

### 3. O que foi reaproveitado do frontend web e o que mudou por ser mobile?

**Reaproveitado (conceitos):** a mesma divisao MVC (o `api.ts` virou `api_cliente.dart`; os
hooks `useSessao`/`useBanco` viraram `SessaoController`/`BancoController`, ambos `ChangeNotifier`);
um unico ponto de rede que anexa o JWT e traduz `detail.erro` em mensagem exibivel; o tratamento
especifico do 401 por token expirado; a regra de particao (`id % 3`) para saber qual agencia
chamar; a `Idempotency-Key` nas transferencias.

**Diferente por ser mobile:**
- **Rede nao confiavel e regra, nao excecao:** no navegador, sem rede, a pagina simplesmente
  falha; no celular, o app tem de continuar util. Dai o cache local, a fila e o status 0
  ("sem conexao") como um caso de primeira classe no cliente HTTP.
- **Endereco das agencias:** no navegador e `localhost`; no emulador Android e `10.0.2.2`, e no
  celular fisico e o IP do computador. O endereco virou campo da tela de login e fica salvo.
- **Armazenamento do token:** em vez de `sessionStorage`, o JWT vai para o armazenamento seguro
  do sistema (Keystore/Keychain via `flutter_secure_storage`), e a sessao sobrevive ao app ser
  fechado - necessario para sincronizar operacoes depois.
- **Ciclo de vida:** o app pode ir para segundo plano a qualquer momento; o polling respeita isso.
- **Android bloqueia HTTP sem TLS** por padrao: foi preciso liberar `usesCleartextTraffic` para
  o ambiente de desenvolvimento (em producao, o certo seria HTTPS).

---

## Parte E - Sincronizacao offline-first no backend (secao 9.6)

### 1. Por que comparar o vetor inteiro, e nao so o saldo?

Porque saldo igual nao significa "nada aconteceu". Exemplos que a comparacao de saldo deixaria
passar:
- um deposito de R$ 50 seguido de um saque de R$ 50 enquanto o app estava offline: o saldo final
  e o mesmo, mas houve duas operacoes que a pessoa nao viu (e que podem ter sido fraude);
- a agencia reiniciou e a conta foi recriada com o mesmo saldo: o vetor volta a zero
  (`relacao: DEPOIS` - o app conhece um "futuro" que a agencia nao tem), e a comparacao de vetores
  detecta isso, a de saldo nao;
- um credito remoto que ainda esta em transito e o saldo coincide por acaso.

O vetor resume **a historia** de eventos que a agencia viu, nao so o estado final. Comparar
vetores responde a pergunta certa: "a agencia viu algum evento que o app nao conhecia quando fez
a operacao?". Alem disso, o vetor tem a mesma semantica em todas as agencias (nao depende do
relogio fisico), e a funcao de comparacao e a mesma do `mesclar_logs.py` do Sprint 2
(`comparar_vetores` em `services/relogio_vetorial.py`, reaproveitada sem copia).

### 2. Qualquer mudanca no vetor da agencia (ate em outra conta) vira conflito. Por que, e como ser mais preciso?

Porque o relogio vetorial e **por agencia**, nao por conta: a posicao `i` conta todos os eventos
da Agencia `i`, de qualquer conta. Um deposito na conta 3 (tambem da Agencia 0) avanca o mesmo
contador que o app guardou para a conta 0, e a agencia nao tem como saber, so pelo vetor, que o
evento nao tocou a conta 0. O teste `test_operacao_em_outra_conta_da_mesma_agencia_tambem_conflita`
mostra isso. Neste projeto ha ainda mais fontes de "falso conflito": as mensagens do Bully
(eleicoes, anuncios) e os creditos remotos recebidos pela fila tambem avancam o vetor.

Isso apareceu de verdade nos meus testes (`app-falso-conflito-eleicao.png`): fiz um deposito
offline de R$ 100 com o vetor `[21, 18, 14]`. Enquanto o app estava em modo aviao, derrubei e
religuei a Agencia 2 para os prints de failover, e as eleicoes levaram o vetor da Agencia 0 para
`[33, 39, 14]` sem nenhuma operacao na conta 0 (o saldo real continuava R$ 550). Ao reconectar, a
agencia respondeu 409. O app mostrou o dialogo, eu escolhi "Aplicar sobre o saldo real", e o
deposito entrou (R$ 650). Com versao por conta, esse conflito nao teria existido.

A simplificacao existe porque reaproveita o relogio que ja existia, sem estado novo, e e
**conservadora**: na duvida recusa, e recusar uma operacao bancaria e muito menos grave que
aplica-la sobre um estado que a pessoa nao viu.

Para ser preciso por conta, seria preciso versionar **a conta**, nao a agencia: guardar em cada
conta o vetor (ou um simples contador de versao) do ultimo evento que a alterou, atualizado em
deposito, saque, transferencia e credito remoto. O `GET /contas/{id}` devolveria a versao da
conta, e a sincronizacao compararia so ela. Com um contador por conta ja basta, porque cada conta
pertence a uma unica agencia (particao, nao replicacao); o vetor completo so seria necessario se
a mesma conta pudesse ser alterada em varias agencias.

### 3. No 409, o app deve descartar, tentar de novo sozinho ou perguntar a pessoa?

**Perguntar a pessoa**, mostrando o estado real. Tentar de novo automaticamente (reenviar com o
`vetorAtual` devolvido) seria trivial e sempre "funcionaria", mas tiraria todo o sentido da
deteccao: a operacao seria aplicada cegamente sobre um estado que a pessoa nao viu - exatamente o
que o 409 existe para impedir. Num banco isso importa: quem sacou R$ 100 offline achando que tinha
R$ 150 talvez nao queira mais sacar se descobrir que, no meio tempo, um debito deixou a conta com
R$ 110. Descartar sozinho tambem e ruim: a pessoa perderia uma operacao que pediu sem saber.

Por isso, no app: a operacao fica na fila como **Conflito** (nao some), o saldo da tela e
substituido pelo saldo real devolvido no 409, e um dialogo explica o que aconteceu e oferece
"Aplicar sobre o saldo real" (reenvia com o vetor novo) ou "Descartar". Detalhes na Parte F.

---

## Parte F - App Flutter offline-first (secao 10.3)

### 1. Qual biblioteca de armazenamento local e por que?

**sqflite** (SQLite). Os dados do app sao duas tabelas pequenas e bem definidas: o cache das
contas (saldo + vetor, chave usuario+conta) e a fila de pendentes, que precisa de **ordem
garantida** (`id AUTOINCREMENT`), de consulta por estado/usuario e de atualizacao de linhas
especificas (marcar conflito, trocar o vetor ao encadear). Isso e exatamente o que um banco
relacional faz bem, com transacoes atomicas - importante para uma fila de operacoes de dinheiro.

Alternativas consideradas:
- **Hive**: mais simples e rapido para chave-valor, mas o pacote original esta sem manutencao
  (existe o fork `hive_ce`), e eu teria de reimplementar ordem e filtros na mao.
- **Drift**: SQLite com tipagem forte e consultas checadas em compilacao - o melhor para um app
  maior, mas exige geracao de codigo (`build_runner`), complexidade demais para duas tabelas.
- **shared_preferences**: so para valores pequenos; usar como fila seria serializar tudo num JSON.

O token, por ser credencial, nao vai para o SQLite: fica no `flutter_secure_storage`.

### 2. O que aconteceu na tela quando a sincronizacao foi recusada?

No teste da tarefa 5 (`app-conflito.png`): com o emulador em modo aviao, fiz um saque de R$ 30
pelo app (foi para a fila com o vetor `[36, 39, 14]`); em seguida depositei R$ 25 na mesma conta
direto pela API (saldo real R$ 715). Ao desligar o modo aviao, sem tocar no app, a agencia
respondeu 409 e o app:

1. troca o saldo da conta pelo **saldo real** devolvido pela agencia (o cache e corrigido);
2. mostra uma SnackBar vermelha "Saque de R$ X NAO foi aplicado: a conta mudou enquanto o app
   estava offline";
3. abre o dialogo **"Conflito na sincronizacao"**, com a operacao, o saldo real e duas opcoes:
   "Aplicar sobre o saldo real" ou "Descartar";
4. mantem a operacao na fila marcada como **Conflito** (icone vermelho, saldo real e vetor), com
   um botao "Resolver" - se a pessoa fechar o app, a decisao continua pendente.

Escolhi "Descartar": o saque saiu da fila e a conta ficou com os R$ 715 reais, sem o saque.

Enquanto houver um conflito sem decisao, as demais pendentes da mesma agencia esperam (a ordem da
fila e preservada). Escolhi essa abordagem pelo motivo da 9.6.3: em dinheiro, o app nao decide
sozinho em cima de um estado que a pessoa nao viu, e nada some sem a pessoa saber.

Dois cuidados complementares da sincronizacao:
- **Encadeamento:** quando uma pendente e aplicada, a agencia devolve o vetor do *proprio evento*
  dela; as proximas pendentes da mesma agencia passam a usar esse vetor. Sem isso, a segunda
  operacao da fila sempre daria conflito com a primeira.
- **Idempotencia:** cada pendente tem um UUID enviado como `Idempotency-Key`. Se a resposta de uma
  sincronizacao bem-sucedida se perder (a rede cai de novo), o reenvio recebe o resultado
  guardado, em vez de aplicar duas vezes.

### 3. Que risco a UI otimista traz para um app bancario, e como reduzi-lo?

O risco e a pessoa **agir com base num saldo que pode nao existir**: ver R$ 200 provisorios
depois de um deposito offline e prometer um pagamento que depende dele; ou, no saque, achar que
o dinheiro ja saiu quando a agencia ainda pode recusar (saldo insuficiente, conflito). Um saldo
otimista errado num banco nao e so um bug de tela, e uma informacao financeira falsa.

Como o design reduz isso:
- **Confirmado e provisorio separados:** o saldo provisorio aparece em italico, com icone de
  relogio e o texto "Saldo provisorio (pendente de sincronizacao). Confirmado pela agencia: R$ X".
  O valor confirmado nunca e alterado pela UI otimista - so pela resposta da agencia.
- **A fila e visivel:** cada pendente aparece com estado, hora e vetor; nada acontece escondido.
- **Limite local:** offline, o app recusa saque/transferencia que deixaria o saldo provisorio
  negativo, e so aceita operacao offline para contas com dado local (nunca "no escuro").
- **Botao honesto:** offline, o botao vira "Guardar para sincronizar", e a mensagem diz "guardado
  no aparelho", nao "concluido".
- **Recusa nunca e silenciosa:** conflito e rejeicao aparecem na fila e em alertas, e o saldo da
  tela e corrigido para o real.

---

## Funcionalidade adicional - indicador de agencias ativas (secao 2.1)

### O que ela faz

O painel de lideranca do app nao mostra so a lider: mostra **as 3 agencias**, cada uma como um
chip verde (respondendo) ou vermelho (fora do ar), com a lider que **aquela** agencia enxerga
("Agencia 0 - ve lider: 2"). A lider ganha uma coroa e borda destacada. A partir disso o app
tambem detecta e exibe:
- **divergencia** entre agencias durante a transicao ("as agencias ainda discordam...");
- **lider que nao responde** antes de as agencias perceberem ("A Agencia 2 nao responde...
  nova eleicao no proximo heartbeat");
- as **ultimas trocas de lideranca observadas pelo app**, com horario (ex.: `14:02:11 Agencia 2
  -> Agencia 1`).

Implementacao: `LiderancaController` consulta `/bully/lider` nas 3 agencias em paralelo a cada
ciclo (o que tambem implementa o "tentar outra agencia" exigido pela Parte D, sem pagar um
timeout por agencia fora do ar); a view esta em `app_mobile/lib/view/painel_lideranca.dart`.

De apoio (nao conta como a funcionalidade adicional): heartbeat e timeout configuraveis por
`BULLY_INTERVALO_MS` e `BULLY_TIMEOUT_MS`.

### Por que escolhi implementa-la

Durante o failover, so "quem e a lider" esconde o mais interessante: o intervalo em que o sistema
ainda nao convergiu. Mostrando o que **cada** agencia pensa, o consenso fica visivel na tela -
da para ver a lider ficar vermelha, as outras ainda apontando para ela, e depois todas mudando
para a nova lider. Tambem e util na pratica: diz a pessoa quais agencias estao fora do ar (e,
portanto, quais contas vao para a fila offline).

### Evidencia

`evidencias/sprint3/app-failover.png` (chips das agencias durante a queda) e
`evidencias/sprint3/app-lider-atual.png`.

---

## Decisoes de design do Sprint 3

### Bully com httpx assincrono, no mesmo event loop

O roteiro sugere `requests` + `threading` para Python. Mantive a decisao do Sprint 2 (aio-pika):
o `ServicoBully` usa `httpx.AsyncClient` e roda no **mesmo event loop** do uvicorn e do consumidor
do RabbitMQ. Assim `lider_atual` e o relogio vetorial so sao tocados por corrotinas desse loop, e
o modelo de concorrencia (sem `await` entre ler e escrever) continua valendo sem lock extra. O
heartbeat e uma tarefa `asyncio` iniciada no `lifespan`, cancelada no desligamento.

### Eleicao em paralelo e com resposta imediata

As agencias de id maior sao consultadas em paralelo (`asyncio.gather`): a eleicao demora no maximo
um timeout, e nao um timeout por agencia fora do ar. E a rota `/bully/eleicao` responde na hora e
roda a eleicao propria em segundo plano (ver 5.5.2).

### Contestacao de lider de id menor

Ver 5.5.2: garante a convergencia para o maior id mesmo quando o anuncio de uma agencia menor
chega depois.

### Vetor devolvido na sincronizacao e o do proprio evento

O `POST /sincronizar` devolve, em `vetorAtual`, o vetor carimbado no evento da propria operacao, e
nao uma leitura nova do relogio. Se outra operacao acontecesse entre as duas leituras, o app
passaria a "conhecer" uma mudanca que nunca viu e deixaria de detectar esse conflito. Pelo mesmo
motivo, no 409 a agencia devolve o vetor *depois* de registrar o evento de conflito.

### Testes

`tests/test_bully.py` simula as 3 agencias em memoria com um `httpx.MockTransport` (tempestade de
eleicoes, queda e volta da lider, contestacao, heartbeat). `tests/test_sincronizacao.py` exercita
o endpoint de sincronizacao pelo `TestClient` do FastAPI (caminho feliz, 409, nova tentativa,
idempotencia, transferencia, autorizacao). No app, `test/widget_test.dart` cobre formatacao,
leitura do JWT, serializacao da fila e a tela de login.

---

## Regressao dos Sprints 1 e 2

Pela API, com as 3 agencias rodando contra um RabbitMQ local (Docker), em 15/11/2026:

| Verificacao | Resultado |
|---|---|
| Login (ana na Agencia 0, bruno na Agencia 1) | ok |
| Criar conta 0 e conta 1 | 201 / 201 |
| Transferencia 0 -> 1 pela fila | "publicada para a Agencia 1"; saldo da conta 1 foi de 50 para 80 |
| `GET /contas/0` sem token | 401 |
| bruno consultando a conta 0 (da ana) | 403 |
| Testes (`python -m pytest tests/`) | 30 passaram (14 do relogio vetorial + 7 do Bully + 9 da sincronizacao) |

| Frontend web: login da ana | ok, painel aberto na Agencia 0 |
| Frontend web: consulta de saldo e transferencia 0 -> 1 | "Transferencia de R$ 30.00 publicada para a Agencia 1"; conta 0 de 715 para 685, conta 1 de 50 para 80 |

A unica mudanca de contrato e aditiva: `GET /contas/{id}` passou a incluir `vetorAtual`, campo
que o frontend web ignora.

Tambem observado no app: o JWT expira em 15 minutos, e o app tratou isso bem no meio do teste
offline - ao reconectar, a primeira requisicao deu 401, o app voltou ao login com o aviso "Sua
sessao expirou... as operacoes pendentes continuam guardadas" e, depois do novo login, retomou a
sincronizacao da fila.

---

## Declaracao de uso de IA

Usei o Claude (Anthropic), no Claude Code, neste sprint. Ele implementou o algoritmo de Bully, o
endpoint de sincronizacao e o app Flutter, escreveu os testes e os scripts de captura e redigiu
a primeira versão dessas respostas. 

---

# Sprint 2 - Mensageria (Publish/Subscribe) e relogio vetorial

Evidencias em `evidencias/sprint2/`. Todas foram geradas pelo script
`agencia/capturar-evidencias-sprint2.sh`, executado contra a instancia RabbitMQ do CloudAMQP
(plano Little Lemur).

| Print | O que mostra |
|-------|--------------|
| `transferencia-assincrona.png` | transferencia 0 -> 1 pela fila, com o log das duas agencias |
| `resiliencia-fila.png` | Agencia 1 fora do ar, mensagem retida na fila e o que acontece quando ela volta |
| `linha-do-tempo-causal.png` | pares concorrentes e o par causal envio -> credito |
| `funcionalidade-adicional.png` | dead-letter queue: falha, fila-mortas, reprocessamento |
| `frontend-regressao.png` | frontend do Sprint 1 fazendo uma transferencia entre agencias pela fila |

---

## Parte B - Relogio vetorial (secao 6.4)

### 1. Com 10 agencias, o que acontece com o tamanho do vetor anexado a cada mensagem? Isso e um problema?

O vetor tem uma posicao por agencia, entao cresce **linearmente**: com 10 agencias, cada mensagem
e cada evento do log carregam 10 inteiros em vez de 3. Para 3 ou 10 agencias isso nao e problema -
sao dezenas de bytes perto do resto da mensagem (`idMensagem`, conta, valor).

O problema aparece em outras duas situacoes:

- **Escala:** com milhares de processos, o vetor passa a ser maior que a propria mensagem, e cada
  comparacao custa O(N). Isso tambem pesa no `mesclar_logs.py`, que compara vetores par a par.
- **Numero de participantes fixo:** o vetor pressupoe que todo mundo sabe quantos processos
  existem. No nosso codigo isso esta em `config.NUMERO_AGENCIAS`, e o schema `MensagemCredito`
  exige um `vetorEnvio` com exatamente esse tamanho. Colocar uma 4a agencia exige reiniciar todas
  com a configuracao nova; uma agencia antiga mandando vetor de 3 posicoes teria a mensagem
  rejeitada.

Solucoes conhecidas para isso: enviar so as posicoes que mudaram, usar *version vectors* por
item de dado em vez de por processo, ou estruturas que crescem e encolhem com os participantes
(*interval tree clocks*). Quando so e preciso uma ordem aproximada, relogios hibridos (HLC)
resolvem com tamanho constante.

### 2. `V1 = [3, 1, 0]` e `V2 = [3, 2, 0]`: qual aconteceu primeiro?

**V1 aconteceu antes de V2.** Comparando posicao a posicao:

| posicao | V1 | V2 | |
|---|---|---|---|
| 0 | 3 | 3 | igual |
| 1 | 1 | 2 | V1 menor |
| 2 | 0 | 0 | igual |

Todas as posicoes de V1 sao menores ou iguais as de V2 e os vetores sao diferentes. Na pratica,
e o que se ve quando a agencia 1 registra mais um evento proprio depois de V1: so a posicao dela
avanca. O caso esta coberto em `tests/test_relogio_vetorial.py`
(`test_pergunta_2_da_secao_6_4_v1_aconteceu_antes`).

### 3. `V1 = [3, 1, 0]` e `V2 = [1, 3, 0]`: qual aconteceu primeiro?

**Sao concorrentes.** Na posicao 0, V1 e maior (3 > 1); na posicao 1, V2 e maior (3 > 1). Nenhum
domina o outro: V1 "sabe" de eventos da agencia 0 que V2 nao conhece, e V2 sabe de eventos da
agencia 1 que V1 nao conhece. Entao nenhum dos dois pode ter influenciado o outro. Coberto por
`test_pergunta_3_da_secao_6_4_concorrentes`.

---

## Parte C - Publish/Subscribe entre agencias (secao 7.5)

### 1. O que aconteceu quando a Agencia 1 voltou? A mensagem "sumiu" por falha da mensageria?

Sequencia observada (`resiliencia-fila.png`):

1. Com a Agencia 1 derrubada, a transferencia de R$ 10 da conta 0 para a conta 1 respondeu
   **HTTP 200** ("publicada para a Agencia 1"), e a `fila-agencia-1` ficou com **1 mensagem**.
2. Ao subir de novo, a Agencia 1 conectou, assinou a fila e consumiu a mensagem na hora:

   ```
   [Agencia 1] consumindo a fila fila-agencia-1
   [Vetor [3, 1, 0]] CREDITO_REMOTO_FALHOU {... 'idConta': 1, 'valor': 10.0,
                     'vetorRecebido': [3, 0, 0], 'motivo': 'conta nao encontrada'}
   ```
3. A fila voltou a 0 mensagens e `GET /contas/1` respondeu **404**.

**A mensageria nao falhou:** a mensagem ficou retida enquanto nao havia consumidor, foi entregue
assim que a agencia voltou, e o vetor mostra a regra 3 funcionando (`[3,0,0]` recebido, `[3,1,0]`
resultante). O credito nao foi aplicado porque a **conta nao existia mais**: as contas vivem na
memoria do processo, e o processo novo da Agencia 1 comecou vazio. A mensagem chegou, mas nao
encontrou onde aplicar o valor.

Com a funcionalidade adicional (dead-letter), esse credito nao e mais descartado: depois de duas
tentativas ele vai para a `fila-mortas` e pode ser reprocessado quando a conta for recriada.

### 2. O que melhorou em relacao ao Sprint 1 e o que continua em aberto?

**O que melhorou:**

- **Desacoplamento no tempo.** No Sprint 1, com a agencia de destino fora do ar, a chamada REST
  falhava na hora (502) e o debito ficava aplicado sem credito (`TRANSFERENCIA_FALHOU`). Agora a
  origem so precisa que o *broker* esteja no ar: a mensagem e duravel (`durable` na fila e
  `persistent` na mensagem) e espera o destino voltar.
- **Falha local detectavel.** Com *publisher confirms* e `mandatory`, a origem sabe se o broker
  aceitou a mensagem. Se nao aceitou, a falha e local e sincrona, e o debito e **estornado**
  (`TRANSFERENCIA_ESTORNADA`, HTTP 503) - coisa que no Sprint 1 nao dava para fazer com seguranca.

**O que continua em aberto** - "a mensagem nao se perde" nao e o mesmo que "o sistema esta
correto":

- **O dinheiro ainda pode sumir.** No teste de resiliencia, a Ana foi debitada em R$ 10 e ninguem
  foi creditado: a soma dos saldos do banco diminuiu. A mensagem estava intacta; o estado da
  agencia e que nao. Isso so se resolve com persistencia das contas e com uma transacao
  distribuida (2PC ou Saga, Sprint 4) que desfaca o debito quando o credito nao for possivel.
- **O 200 mudou de sentido.** Agora ele significa "publicada", nao "creditada". A origem nao fica
  sabendo se o credito foi aplicado; nao ha confirmacao de volta nem compensacao automatica.
- **Entrega pelo menos uma vez.** O ack e enviado depois de aplicar o credito. Se a agencia cair
  entre aplicar e confirmar, o RabbitMQ reentrega e o credito seria aplicado duas vezes. A
  mensagem ja carrega um `idMensagem` unico, que e o que permitiria um consumidor idempotente.
- **Caso ambiguo na publicacao.** Se a confirmacao do broker nao chegar a tempo (timeout), o
  codigo estorna, mas a mensagem pode ter sido gravada mesmo assim.

### 3. O consumidor processa creditos sem verificar JWT. Isso e um problema de seguranca?

**Sim, em principio.** A fronteira de confianca mudou de lugar. No Sprint 1, a rota
`/contas/{id}/creditar-remoto` so aceitava um JWT de servico (`tipo: servico`); quem nao tivesse a
chave nao conseguia creditar conta nenhuma. Com a mensageria essa rota deixou de existir, e o
consumidor aplica **qualquer** mensagem que chegue na fila da agencia.

Hoje, quem consegue publicar na exchange e quem tem a URL AMQP da instancia - usuario e senha do
vhost do CloudAMQP. No meu ambiente de desenvolvimento, isso e so eu: a URL fica em `agencia/.env`,
que esta fora do Git. Mas as 3 agencias usam o **mesmo** usuario, com permissao total no vhost.
Quem obtiver essa URL publica `agencia.1.creditar` com qualquer valor e credita qualquer conta, sem
passar por login nem por autorizacao de dono da conta. A validacao do schema `MensagemCredito`
barra mensagens malformadas, mas nao mensagens forjadas.

O que eu faria num sistema real:

- **Um usuario do broker por agencia, com permissoes restritas:** cada agencia so le a propria fila
  e so escreve em `iceibank.eventos`. Isso limita o estrago se uma credencial vazar.
- **Assinar a mensagem** (HMAC ou JWT de servico) e verificar no consumidor. Um detalhe observado
  aqui: o token de servico do Sprint 1 expirava em 30 s, e isso nao serve para mensageria, porque
  uma mensagem pode ficar horas na fila enquanto a agencia esta fora do ar. A validade precisa ser
  longa, e o `idMensagem` passa a ser necessario para impedir que a mesma mensagem assinada seja
  reenviada (replay).
- Manter TLS na conexao, o que ja acontece hoje (`amqps://`).

---

## Parte D - Linha do tempo causal (secao 8.3)

### 1. O que, no relogio vetorial, torna possivel a comparacao confiavel?

O vetor guarda **um contador por agencia**: a posicao `i` diz quantos eventos da agencia `i` o
evento "conhece", seja porque aconteceram antes dele na mesma agencia, seja porque chegaram por
mensagem. Por isso a comparacao vale nos **dois sentidos**:

- a aconteceu-antes de b **se e somente se** V(a) <= V(b) posicao a posicao (e V(a) != V(b));
- se nenhum domina o outro, os eventos sao comprovadamente concorrentes.

O Lamport so garante a ida (a -> b implica L(a) < L(b)). Ele resume tudo num numero e perde a
informacao de **qual** agencia contribuiu para aquele valor, entao dois numeros diferentes nao
dizem se houve relacao causal.

### 2. Um par classificado como concorrente no meu teste faz sentido?

Do `linha-do-tempo-causal.png`:

```
agencia-2 CRIAR_CONTA [0,0,1]  x  agencia-0 TRANSFERENCIA_ENVIADA [3,0,0]
```

Faz sentido. A Carla criou a conta 2 na Agencia 2 enquanto a Ana transferia para o Bruno a partir
da Agencia 0. Nessa execucao nenhuma mensagem trafegou entre a Agencia 0 e a Agencia 2. O vetor da
Agencia 2 tem 0 na posicao da Agencia 0 (ela nao sabia de nada que a Agencia 0 fez), e o vetor da
Agencia 0 tem 0 na posicao da Agencia 2. Nenhum dos eventos poderia ter influenciado o outro.

A mesma saida mostra o contraste: `agencia-0 TRANSFERENCIA_ENVIADA [3,0,0]` aparece como
**aconteceu-ANTES** de `agencia-1 TRANSFERENCIA_CREDITO_REMOTO [3,2,0]`, e o script confere que esse
par **nao** esta entre os 13 concorrentes. O credito so existiu porque a mensagem foi enviada.

A listagem por hora de parede colocou a criacao da conta da Carla em primeiro lugar, mas isso so
reflete qual requisicao chegou primeiro no relogio da maquina, nao uma relacao de causa.

### 3. O algoritmo O(n^2) seria um problema com milhoes de eventos? Como escalar?

Seria inviavel: um milhao de eventos da cerca de 5 x 10^11 pares, cada um com uma comparacao de
vetor. E a propria saida nao serviria para nada, porque a maioria dos pares entre agencias
diferentes seria concorrente.

Formas de tornar a analise escalavel:

- **Usar a estrutura do problema.** Os eventos de uma mesma agencia ja estao totalmente ordenados
  e os vetores so crescem. Para um evento `e` da agencia A, os eventos da agencia B concorrentes a
  ele formam um **intervalo** contiguo: comecam depois do evento de numero `V(e)[B]` e terminam
  antes do primeiro evento de B que ja conhece `e`. Esse limite sai por busca binaria. O custo cai
  para O(n log n) por par de agencias, e o resultado e representado como intervalos, nao como
  milhoes de pares.
- **Restringir a pergunta.** Em geral so interessam concorrencias que podem dar conflito, por
  exemplo operacoes sobre a **mesma conta**. Agrupar por conta antes de comparar reduz muito o n.
- **Janela de tempo e processamento incremental.** Analisar em fluxo, comparando cada evento novo
  so com os de uma janela recente, em vez de reprocessar o historico inteiro.

---

## Funcionalidade adicional - dead-letter queue (secao 2.1)

### O que ela faz

Mensagens de credito que nao podem ser processadas deixam de ser descartadas e vao para uma fila
separada, a `fila-mortas`, de onde podem ser inspecionadas e reprocessadas.

- **Topologia:** exchange `iceibank.mortas` (fanout, duravel) ligada a `fila-mortas` (duravel). As
  filas das agencias sao declaradas com o argumento `x-dead-letter-exchange: iceibank.mortas`.
- **Politica de nova tentativa** (`services/mensageria.py`): se o processamento falha na primeira
  entrega, a mensagem volta para a fila (`reject(requeue=True)`). Se falha de novo (mensagem
  marcada como `redelivered`), o consumidor a rejeita sem reenfileirar e o **proprio RabbitMQ** a
  move para a `fila-mortas`, com o cabecalho `x-death` dizendo de qual fila veio e por que.
- **O que conta como falha:** conta de destino inexistente (o cenario do teste de resiliencia) e
  mensagem malformada. O controller levanta `CreditoNaoAplicado` e registra
  `CREDITO_REMOTO_FALHOU` com `tentativa` e `destino`.
- **Ferramenta de operacao:** `python mensagens_mortas.py` lista a fila-mortas sem remover nada;
  `python mensagens_mortas.py --reprocessar` republica cada mensagem na routing key original.
- **Migracao:** filas criadas antes desta funcionalidade nao tem o argumento, e o RabbitMQ nao
  deixa alterar argumentos de uma fila existente. Ao subir, a agencia recria essas filas
  automaticamente, **somente se estiverem vazias**, para nao perder credito.

### Por que escolhi implementa-la

Ela ataca diretamente o problema que o teste de resiliencia expos. Sem ela, o credito para a conta
perdida era registrado como falha e a mensagem era confirmada (ack): o valor saia da conta da Ana e
desaparecia. Com ela, o credito fica guardado e recuperavel, e o sistema passa a distinguir falha
temporaria (vale tentar de novo) de falha que precisa de intervencao.

### Evidencia

`evidencias/sprint2/funcionalidade-adicional.png`: transferencia de R$ 30 para a conta 1
inexistente -> duas tentativas no log da Agencia 1 -> mensagem na `fila-mortas` com motivo
`rejected` -> conta 1 recriada e mensagem reprocessada -> saldo da conta 1 passa de 50 para
**80** e a fila-mortas volta a 0. O vetor do credito final (`[3, 4, 0]`) mostra que o
reprocessamento preservou a causalidade original: o `vetorEnvio` continua sendo `[3, 0, 0]`.

---

## Decisoes de design do Sprint 2

### Cliente RabbitMQ: aio-pika em vez de pika

O roteiro sugere o `pika`, mas ele e bloqueante: em FastAPI, o consumidor teria de rodar numa
thread separada. Ai `contas` e o relogio passariam a ser acessados por duas threads, o
`asyncio.Lock` do relogio nao protegeria entre elas, e a garantia do Sprint 1 (sem `await` entre a
checagem de saldo e o debito, o trecho e atomico no event loop) deixaria de valer. Com o
`aio-pika`, o consumidor e iniciado no `lifespan` do FastAPI e roda no **mesmo event loop** do
uvicorn, entao o modelo de concorrencia continua o mesmo. O `connect_robust` tambem reconecta
sozinho se o broker cair, o que foi observado nos testes.

### Toda agencia declara a topologia inteira

Se cada agencia declarasse so a propria fila, uma agencia que nunca subiu naquele broker nao teria
fila, e o RabbitMQ descartaria em silencio uma mensagem com a routing key dela. Por isso cada
agencia declara a exchange, as 3 filas e os bindings (a declaracao e idempotente), e a publicacao
usa `mandatory=True` com *publisher confirms*, para que uma falha de roteamento vire excecao.

### Debito antes de qualquer `await`

Com o consumidor dividindo o event loop com as requisicoes HTTP, passou a importar ainda mais que
nao haja ponto de suspensao entre a checagem de saldo e o debito. Nas transferencias e no saque, o
debito agora e aplicado **antes** de `await relogio.evento_local()`.

### `idMensagem` e evento `TRANSFERENCIA_ENVIADA`

Cada transferencia entre agencias gera um UUID que vai na mensagem e no log das duas pontas. E ele
que permite ao `mesclar_logs.py` casar envio e recebimento (e provar o par causal), a
`fila-mortas` identificar o credito, e, no futuro, deduplicar reentregas.

### Token de servico removido

A rota `creditar-remoto` e o token de servico do Sprint 1 viraram codigo morto e foram removidos.
O que substitui essa protecao e discutido na pergunta 3 da Parte C.

### Credenciais do broker fora do Git

A `RABBITMQ_URL` carrega usuario e senha, e o repositorio e publico. Ela e lida de
`agencia/.env` (python-dotenv), que esta no `.gitignore`; o repositorio traz so um
`agencia/.env.example`.

### Instancia CloudAMQP

O plano gratis que o CloudAMQP oferece por padrao hoje ("Loyal Lemming") e LavinMQ, nao RabbitMQ.
Usei o **Little Lemur**, que e RabbitMQ, para seguir o roteiro.

---

## Regressao do Sprint 1 (verificada, nao presumida)

Com as agencias rodando contra o CloudAMQP, em 29/09/2026:

| Verificacao | Resultado |
|---|---|
| Login pelo frontend (bruno na Agencia 1, ana na Agencia 0) | ok |
| Criar conta pelo frontend | "Conta 1 criada na Agencia 1" / "Conta 0 criada na Agencia 0" |
| Transferencia 0 -> 1 pelo frontend | "publicada para a Agencia 1; o credito sera aplicado de forma assincrona", vetor `[3, 0, 0]` |
| Saldo da conta 1 depois da transferencia | 80 (50 + 30), credito aplicado pela fila |
| `GET /contas/0` sem token | 401 |
| `GET /contas/0` com token invalido | 401 |
| bruno consultando a conta 0 (da ana) | 403 (autorizacao por dono da conta continua valendo) |
| `POST /contas/1/creditar-remoto` (rota do Sprint 1) | 404 (removida, como pede o roteiro) |
| Testes do relogio vetorial (`python -m pytest tests/`) | 14 passaram |

---

## Declaracao de uso de IA

Usei o Claude (Anthropic) como assistente neste sprint, no chat e no Claude Code: para discutir a arquitetura (escolha do
aio-pika, topologia de filas, dead-letter), gerar e revisar o codigo, escrever os testes e o script
de captura de evidencias, e redigir a primeira versao destas respostas. Executei todos os cenarios
na minha maquina contra a minha instancia do CloudAMQP, conferi os resultados nos prints e sou
capaz de explicar e defender cada trecho entregue.

O video de apresentacao tambem foi feito com o Claude: ele escreveu o roteiro que eu li e gravei.

---

# Sprint 1 - API REST/MVC e relogio de Lamport

## Parte B - Relogio de Lamport e registro de eventos (secao 6.4)

### 1. Por que o relogio de Lamport usa `max(contador_local, timestampRecebido) + 1` ao receber uma mensagem, em vez de simplesmente adotar o timestamp recebido diretamente?

Porque adotar o timestamp recebido diretamente permitiria que o relogio **retrocedesse**, e um
relogio que anda para tras quebra a propriedade que justifica o algoritmo inteiro.

Suponha que a Agencia 1 ja processou 20 eventos proprios (contador 20) e recebe uma mensagem
carimbada com 5. Se ela simplesmente adotasse 5, o proximo evento local dela receberia timestamp 6 -
menor que o timestamp 20 de um evento que ja tinha acontecido antes dele *na propria agencia*.
A relacao "aconteceu-antes" dentro de um mesmo processo, que e a mais obvia de todas, ficaria
invertida na linha do tempo.

O `max` garante que o relogio nunca anda para tras: ele fica no maior valor entre o que a agencia ja
sabia e o que o remetente informou. E o `+ 1` garante a desigualdade **estrita**: o evento de
recebimento precisa ser estritamente maior que o envio, senao os dois ficariam empatados e a
ordem causal entre eles - que existe de verdade, porque nao se recebe algo antes de ser enviado -
se perderia.

Na pratica, isso apareceu no nosso log. A Agencia 0 enviou um credito remoto com `ao_enviar()` = 8;
a Agencia 1, que estava no contador 1, aplicou `max(1, 8) + 1 = 9`:

```
[Lamport 8] agencia-0 - TRANSFERENCIA_DEBITO {"idOrigem": 0, "idDestino": 1, "agenciaDestino": 1}
[Lamport 9] agencia-1 - TRANSFERENCIA_CREDITO_REMOTO {"timestampRecebido": 8, "chamadaPor": "agencia-0"}
```

O credito ficou com timestamp maior que o envio, que e exatamente o que se espera de dois eventos
causalmente ligados.

### 2. Se a Agencia 0 esta no evento de contador 10 e recebe uma mensagem com timestamp 3, qual o novo valor do contador? O que isso implica sobre agencias rapidas versus lentas?

O novo valor e **11**: `max(10, 3) + 1 = 11`. A mensagem "atrasada" nao puxa o relogio para tras;
ela so consome um tique, como qualquer outro evento.

A implicacao e que **os contadores das agencias nao sao comparaveis como medida de tempo ou de
volume de trabalho**. Uma agencia que processa muitos eventos sobe o contador rapidamente por conta
propria; uma agencia ociosa fica com contador baixo. Quando a lenta recebe uma mensagem da rapida,
ela da um salto e se alinha (`max`); quando acontece o contrario, a rapida praticamente ignora o
valor recebido.

Ou seja, o relogio logico so sincroniza na direcao "para cima", e apenas quando ha troca de
mensagem. Duas agencias que nunca conversam podem ficar arbitrariamente distantes em contador sem
que isso signifique nada sobre a ordem real dos seus eventos. Foi o que aconteceu nos nossos testes:
a Agencia 0 chegou ao contador 21 enquanto a Agencia 2 estava em 8, simplesmente porque recebeu mais
operacoes - nao porque seus eventos sejam "mais recentes".

---

## Parte D - Transferencias (secao 8.3)

### 1. Por que a transferencia local nao precisa de `ao_enviar()` / `ao_receber()`, enquanto a transferencia entre agencias precisa?

Porque as regras 2 e 3 de Lamport existem para sincronizar **processos diferentes**, e na
transferencia local nao ha dois processos: o debito e o credito acontecem na memoria da mesma
agencia, no mesmo processo, sem nenhuma mensagem trocada.

O relogio logico serve para estabelecer ordem causal entre eventos que, de outra forma, nao teriam
como ser comparados - eventos em maquinas distintas, sem relogio fisico comum. Dentro de um unico
processo esse problema nao existe: os eventos ja sao naturalmente sequenciais, e dois
`evento_local()` consecutivos (regra 1) bastam para registrar que o debito veio antes do credito.

Na transferencia entre agencias, sim: a Agencia de origem faz `ao_enviar()` e anexa o valor no corpo
da requisicao; a Agencia de destino faz `ao_receber(timestamp)` e ajusta seu proprio contador. Sem
isso, os relogios das duas agencias evoluiriam de forma completamente independente e a linha do
tempo unificada nao teria como colocar o credito depois do debito.

### 2. Reproduza a falha conhecida e observe o saldo da conta de origem depois do erro. Ele foi revertido?

**Nao foi revertido.** Com a Agencia 1 derrubada, a conta 0 tinha saldo 50,00. Apos a tentativa de
transferir 25,00 para a conta 1, a API respondeu HTTP 502 e o saldo da conta 0 ficou em **25,00** -
o dinheiro saiu da origem e nunca chegou ao destino. A Agencia 0 registrou a inconsistencia:

```json
{"agencia": "agencia-0", "tipo": "TRANSFERENCIA_FALHOU", "timestampLamport": 15,
 "detalhes": {"idOrigem": 0, "idDestino": 1, "valor": 25.0, "agenciaDestino": 1,
 "erro": "ConnectError: All connection attempts failed",
 "inconsistencia": "debito aplicado sem credito correspondente"}}
```

Em termos de consistencia, o sistema violou a **atomicidade**: a transferencia e conceitualmente uma
operacao unica ("debita aqui E credita la"), mas foi executada como duas operacoes independentes, e
a segunda falhou depois que a primeira ja tinha efeito. O sistema ficou em um estado que nenhuma
sequencia valida de operacoes bancarias poderia produzir - a soma dos saldos das 3 agencias diminuiu
sem que ninguem sacasse.

Vale notar o que o sistema **acertou**: ele nao escondeu o problema. Devolveu 502 em vez de fingir
sucesso, informou o valor em transito na resposta, e deixou o rastro no log. Um operador humano
consegue detectar e corrigir manualmente. O que falta e a correcao ser automatica.

### 3. Duas formas possiveis de corrigir isso no Sprint 4

**Two-Phase Commit (2PC).** Um coordenador conduz a operacao em duas fases. Na fase de preparacao,
ele pergunta as duas agencias se elas conseguem executar sua parte e as duas reservam os recursos
(a origem bloqueia o valor sem debitar de fato) e respondem "pronto". So se todas responderem
positivamente o coordenador emite o commit na fase 2. Se qualquer uma falhar ou nao responder, ele
emite abort e ninguem aplica nada. A vantagem e a atomicidade forte; o custo e que os recursos ficam
bloqueados durante o protocolo e a queda do coordenador entre as fases trava os participantes.

**Saga com transacao compensatoria.** Cada etapa e aplicada e confirmada localmente na hora, mas
toda etapa tem uma etapa inversa registrada. Se o credito no destino falhar, a Saga dispara
automaticamente a compensacao "estornar debito na origem", que devolve o valor. Nao ha bloqueio e o
sistema escala melhor, mas a consistencia e eventual: existe uma janela real em que o dinheiro esta
faltando, e a compensacao precisa ser idempotente e sobreviver a reinicializacoes - o que se
encaixa bem com a chave de idempotencia ja implementada neste sprint.

---

## Parte E - Linha do tempo unificada (secao 10.3)

### Observacao do passo 3 da tarefa

Rodando `mesclar_logs.py` apos gerar operacoes simultaneas nas 3 agencias, apareceram varios
empates. Dois casos ilustram bem a diferenca:

**Caso A - eventos genuinamente concorrentes.** No Lamport 4:

```
[Lamport 4] (21:03:55.096) agencia-0 - SAQUE     {"id": 0, "valor": 15.0}
[Lamport 4] (21:07:33.537) agencia-2 - DEPOSITO  {"id": 2, "valor": 5.0}
[Lamport 4] (21:07:33.552) agencia-1 - DEPOSITO  {"id": 1, "valor": 5.0}
```

Sao tres eventos **concorrentes**: nenhum influenciou o outro. Cada agencia chegou ao contador 4
contando os proprios eventos, sem nunca ter trocado mensagem com as outras ate ali. O empate nao
significa simultaneidade - significa ausencia de relacao causal. E a hora de parede confirma que
nao houve simultaneidade nenhuma: o saque da Agencia 0 aconteceu quase 4 minutos antes dos outros
dois.

**Caso B - empate entre eventos de historias diferentes.** No Lamport 9:

```
[Lamport 9] (21:04:14.075) agencia-1 - TRANSFERENCIA_CREDITO_REMOTO {"timestampRecebido": 8}
[Lamport 9] (21:04:14.098) agencia-0 - TRANSFERENCIA_DEBITO {"idOrigem": 0, "idDestino": 1}
```

Aqui o credito remoto da Agencia 1 tem relacao causal com o *envio* da Agencia 0 (timestamp 8), mas
**nao** com o debito da Agencia 0 que empatou com ele - esse debito e de uma transferencia
posterior, disparada depois. Os dois eventos de Lamport 9 sao concorrentes entre si, apesar de um
deles pertencer a uma cadeia causal que passa pela outra agencia.

**A ordem por hora de parede bate com a ordem por Lamport?** Nao, e nem deveria. Nos empates do
Lamport 4, 5 e 6, a ordem por hora fisica coloca a Agencia 0 primeiro (21:03/21:04) e as demais
minutos depois (21:07), enquanto o Lamport nao os ordena de forma alguma. E no Lamport 1 ha eventos
separados por quase 4 minutos de relogio fisico. Isso reforca o ponto do algoritmo: o relogio logico
nao esta medindo tempo, esta medindo **dependencia causal**. A hora de parede so foi guardada para
essa comparacao - nenhuma decisao do sistema depende dela.

### 1. Lamport garante ida mas nao a volta. O que isso significa ao ver dois eventos com timestamps diferentes?

Significa que `ts(A) < ts(B)` **nao prova** que A influenciou B. A garantia so vale em uma direcao:
se A aconteceu-antes de B causalmente, entao com certeza `ts(A) < ts(B)`. Lendo a linha do tempo de
tras para frente, a inferencia nao se sustenta.

Concretamente: ver `TRANSFERENCIA_DEBITO` no Lamport 7 e `DEPOSITO` no Lamport 16 nao autoriza dizer
que o debito influenciou o deposito. Pode ser que sim, pode ser que sejam completamente
independentes e a diferenca venha so de quantos eventos locais cada agencia processou pelo caminho.
O que a ordem por Lamport permite afirmar com seguranca e o **contrapositivo**: se `ts(A) >= ts(B)`,
entao A definitivamente *nao* causou B.

Na pratica, a linha do tempo unificada e uma ordem total valida (nunca contradiz a causalidade), mas
que inventa ordem onde nao havia nenhuma.

### 2. Lamport sozinho distingue "concorrentes" de "A antes de B"? Por que isso motiva o relogio vetorial?

Nao distingue. Olhando so os inteiros do log, e impossivel dizer se os dois eventos do Lamport 9
sao concorrentes ou se um causou o outro - a informacao simplesmente nao esta la. Um unico contador
colapsa toda a historia do sistema em um numero, e nesse achatamento a informacao de *quais*
processos contribuiram para aquele estado se perde.

O relogio vetorial resolve isso guardando um contador **por processo**: cada agencia carrega
`[c0, c1, c2]`, o que ela sabe do progresso de cada uma das tres. A comparacao passa a ser
componente a componente: A aconteceu-antes de B se todo componente de A e menor ou igual ao de B e
pelo menos um e estritamente menor; se nenhum dos dois domina o outro, eles sao **provadamente
concorrentes**. Isso da a volta que falta no relogio de Lamport, e e por isso que ele e o tema do
Sprint 2 - onde a comunicacao passa a ser indireta (pub/sub) e saber quem viu o que fica ainda mais
critico.

---

## Parte F - Autenticacao JWT (secao 11.3)

### 1. Autenticacao vs autorizacao. Sua implementacao verifica so uma, ou as duas?

**Autenticacao** responde "quem e voce" - validar credenciais e confirmar identidade.
**Autorizacao** responde "voce pode fazer isso" - decidir se a identidade ja confirmada tem
permissao para a operacao pedida.

Esta implementacao faz **as duas**, e foi por isso que escolhi o modelo de credencial "usuario dono
de contas" em vez de um operador generico:

- **Autenticacao:** `POST /auth/login` valida usuario e senha e emite um JWT assinado. A dependencia
  `usuario_autenticado` rejeita com 401 qualquer requisicao sem token, com token invalido ou expirado.
- **Autorizacao:** o token carrega a claim `contas` com os ids que aquele usuario possui, e a funcao
  `exigir_dono_da_conta` compara essa lista com a conta que a requisicao quer operar. Se nao bater,
  responde **403 Forbidden** - status diferente do 401 de proposito, porque o problema nao e a
  identidade, e a permissao.

**Um usuario autenticado consegue sacar de uma conta que nao e dele?** Nao. Testado:

```
$ curl -s http://localhost:4001/contas/1 -H "Authorization: Bearer $TOKEN_ANA"
{"detail":{"erro":"Usuario 'ana' nao e dono da conta 1."}}   [HTTP 403]
```

A verificacao cobre consulta, deposito, saque, criacao de conta e a origem da transferencia. A
**conta de destino** de uma transferencia deliberadamente nao exige propriedade - transferir para
terceiros e justamente o caso de uso normal de um banco.

### 2. Por que o servidor nao precisa consultar um banco para validar a assinatura? O que isso implica sobre escalabilidade?

Porque o JWT e **auto-contido e assinado**. O token carrega os proprios dados (usuario, contas,
expiracao) e um HMAC-SHA256 calculado sobre eles com a chave secreta. Para validar, a agencia
recalcula o HMAC com a mesma chave e compara: se bater, o conteudo nao foi adulterado e veio de quem
tem a chave. A verificacao e puramente local e criptografica - nao ha nada para consultar.

Sessao em memoria no servidor funciona de forma oposta: o cliente manda um id opaco e o servidor
precisa procurar o que aquele id significa. Isso cria **estado compartilhado**, e estado compartilhado
e o inimigo da escalabilidade horizontal. Com sessoes, ou todas as instancias consultam um repositorio
central (que vira gargalo e ponto unico de falha), ou o balanceador precisa amarrar cada usuario
sempre a mesma instancia (sticky sessions, que atrapalha failover e rebalanceamento).

No ICEIBank isso e visivel: as 3 agencias compartilham a chave secreta, entao **um token emitido
pela Agencia 0 e aceito pelas Agencias 1 e 2** sem que elas troquem uma unica mensagem entre si -
o que e essencial, porque o frontend pode usar qualquer agencia como porta de entrada.

O preco e a revogacao. Como nao ha consulta, nao ha onde marcar "este token nao vale mais": um token
roubado continua valido ate expirar. E por isso que a expiracao e curta (15 minutos).

### 3. O que aconteceria se a chave secreta vazasse?

Seria comprometimento total da autenticacao. Com HS256 a mesma chave assina e verifica, entao quem
tem a chave **forja qualquer token**: bastaria montar um payload com `"sub": "ana"` e
`"contas": [0,1,2,3,4,5]`, assinar, e operar todas as contas do banco. As 3 agencias aceitariam,
porque a assinatura seria matematicamente valida - do ponto de vista delas, nada distingue um token
forjado de um legitimo.

E pior neste sistema por dois motivos. Primeiro, a chave e compartilhada pelas 3 agencias: vazar em
uma compromete as tres. Segundo, o atacante tambem forjaria **tokens de servico** (`tipo: servico`),
chamando `creditar-remoto` diretamente e creditando qualquer conta com qualquer valor, se passando
por outra agencia.

Como a validacao nao consulta estado, nao ha lista de revogacao para conter o estrago: a unica
resposta e trocar a chave, o que invalida de uma vez todos os tokens em circulacao e forca todo
mundo a logar de novo. Por isso a chave e lida de variavel de ambiente (`JWT_SEGREDO`) e nao fica
fixa no codigo - em producao ela viria de um cofre de segredos, com rotacao periodica. Uma alternativa
estrutural seria assinatura assimetrica (RS256): as agencias so precisariam da chave publica para
verificar, e a chave privada de assinatura ficaria em um unico servico de autenticacao, reduzindo
bastante a superficie de exposicao.

---

## Parte G - Frontend (secao 12.3)

### 1. Como o frontend "lembra" de reenviar o token em cada requisicao?

O token e guardado no `localStorage` logo apos o login e reanexado automaticamente por um ponto
unico de saida de rede.

O mecanismo tem duas pecas, ambas na camada Model:

1. **`model/sessao.ts`** e o unico modulo do app que toca no `localStorage` (leitura e escrita
   envolvidas em `try/catch`, porque navegador em modo privado pode bloquear o acesso).
2. **`model/api.ts`** expoe uma funcao interna `requisicao()` pela qual **toda** chamada a API passa.
   Antes de disparar o `fetch`, ela le o token da sessao e injeta o cabecalho
   `Authorization: Bearer <token>`.

Nenhum componente de tela monta cabecalho por conta propria. Isso significa que nao existe a
possibilidade de um botao novo "esquecer" de mandar o token: quem quiser falar com a API
obrigatoriamente passa por esse funil. E o mesmo motivo pelo qual o tratamento de erro tambem e
uniforme - a traducao do corpo de erro da API em mensagem exibivel acontece no mesmo lugar.

### 2. Se o token expirar no meio de uma operacao, o que acontece?

A pessoa e avisada explicitamente; nao ve um erro generico.

O fluxo e: a agencia responde 401 com `{"erro": "Token expirado. Faca login novamente."}`; a
`requisicao()` detecta o 401 e marca o erro com a flag `expirado`; o controller `useSessao.tratarFalha`
limpa a sessao e devolve a pessoa para a tela de login com a mensagem:

> *"Sua sessao expirou durante a operacao. Faca login novamente - a operacao NAO foi concluida."*

A segunda frase e deliberada. Em um app bancario, a duvida imediata de quem foi interrompido no meio
de uma transferencia e "o dinheiro saiu ou nao?". Como o 401 e barrado pela dependencia de
autenticacao **antes** de o controller tocar em qualquer saldo, nada foi aplicado - e a interface
diz isso, em vez de deixar a pessoa no escuro.

Distingo tambem "token expirado" de "token invalido/ausente", que produz uma mensagem diferente
("Sua sessao nao e mais valida"). O caso de rede indisponivel tem seu proprio texto, indicando qual
agencia nao respondeu.

### 3. Onde ficam o "M", o "V" e o "C" no seu frontend?

Existem de forma clara - a separacao e o proprio layout de pastas, escolhida justamente para
espelhar o MVC do backend:

| Camada | Pasta | Conteudo | Responsabilidade |
|--------|-------|----------|------------------|
| **Model** | `src/model/` | `tipos.ts`, `api.ts`, `sessao.ts` | Formato dos dados, comunicacao com as agencias, persistencia do token. Nao conhece React. |
| **View** | `src/view/` | `LoginView.tsx`, `PainelView.tsx` | Renderizacao e captura de input. Recebe tudo por props e nao chama a API diretamente. |
| **Controller** | `src/controller/` | `useSessao.ts`, `useBanco.ts` | Traduz acao da interface em chamada do Model, e resultado do Model em estado de tela. |

O `App.tsx` faz a amarracao: decide qual View mostrar conforme o estado da sessao e injeta nela as
acoes vindas dos Controllers.

**Sendo honesto sobre onde a separacao nao e perfeita:** as Views guardam o estado dos proprios
campos de formulario com `useState` local (o texto digitado no campo "valor", por exemplo). Em um
MVC de livro, isso seria estado de Model. Deixei assim porque e input transitorio, que so vira dado
de dominio no momento em que o botao e clicado - centralizar cada tecla no controller adicionaria
indirecao sem beneficio real. A fronteira que importa foi mantida: **nenhuma View chama `fetch`, e
nenhum modulo do Model importa React**.

Vale registrar que o MVC do React nao e o MVC classico do backend: nao ha um Controller recebendo a
requisicao e escolhendo a View. O que existe e uma separacao analoga de responsabilidades, com hooks
no papel de Controller.

---

## Funcionalidade adicional (secao 2.1)

**Funcionalidade escolhida:** idempotencia de transferencias via cabecalho `Idempotency-Key`.

### O que ela faz

O cliente pode enviar um cabecalho `Idempotency-Key` junto com `POST /transferencias`. A agencia
guarda o resultado da operacao associado aquela chave. Se a **mesma chave** chegar de novo:

- a transferencia **nao** e reexecutada - nenhum debito adicional acontece;
- a resposta original e devolvida, marcada com `"repetida": true`;
- um evento `TRANSFERENCIA_REPETIDA_IGNORADA` e gravado no log, com o timestamp de Lamport, para que
  a repeticao fique visivel na linha do tempo em vez de silenciosa.

Ha ainda o tratamento de duas chamadas simultaneas com a mesma chave: enquanto a primeira esta em
andamento a chave fica marcada, e a segunda recebe **409 Conflict** em vez de duplicar a operacao.
E se a transferencia falhar, a chave e liberada - retentar depois de um erro precisa continuar
funcionando, senao a idempotencia viraria um bloqueio permanente.

Evidencia do comportamento (a mesma transferencia de R$ 10,00 enviada 3 vezes):

```
envio 1: {"mensagem":"Transferencia concluida (entre agencias).","saldoOrigem":50.0,"timestampLamport":10}
envio 2: {"mensagem":"Transferencia concluida (entre agencias).","saldoOrigem":50.0,"repetida":true}
envio 3: {"mensagem":"Transferencia concluida (entre agencias).","saldoOrigem":50.0,"repetida":true}

saldo da origem: 60.0 -> 50.0   (debitou 10, nao 30)
saldo do destino: 40.0 -> 50.0  (creditou 10, nao 30)
```

### Por que escolhi implementa-la

Porque ela ataca um problema que **este sprint cria e nao resolve**, e prepara o terreno para o
Sprint 4.

A Parte D termina com uma inconsistencia conhecida: quando a chamada entre agencias falha, o cliente
recebe 502 sem saber se o credito foi aplicado ou nao. A reacao natural de qualquer cliente diante
de um erro de rede e **tentar de novo** - e sem idempotencia, se a falha tiver ocorrido *depois* de a
agencia de destino processar o credito (por exemplo, um timeout na resposta de volta), essa
retentativa aplicaria a transferencia uma segunda vez. O erro de rede vira dinheiro duplicado.

Alem disso, a chave de idempotencia e pre-requisito pratico das duas solucoes do Sprint 4: tanto o
commit de um 2PC quanto a compensacao de uma Saga precisam ser reexecutaveis com seguranca, porque
podem ser reenviados apos falha do coordenador. Implementar isso agora significa que o Sprint 4 vai
construir sobre uma base que ja tolera reentrega, em vez de ter que voltar e adicionar.

Escolhi essa em vez de um health-check ou de um limite de saque porque as outras seriam validacoes
locais, sem relacao com os problemas de sistemas distribuidos que a disciplina esta tratando.

### Evidencia

`evidencias/sprint1/funcionalidade-adicional.png`

---

## Decisoes de design

### Modelo de credenciais adotado na autenticacao (Parte F, requisito 1)

**Decisao:** login por **usuario e senha**, onde cada usuario e dono de um conjunto de contas, e o
token carrega esse conjunto na claim `contas`.

```json
{"sub": "ana", "tipo": "usuario", "contas": [0, 3], "iat": ..., "exp": ...}
```

**Justificativa.** Considerei tres modelos:

1. **Operador unico do banco** - um login generico que libera tudo. Rejeitado: sem nocao de dono, o
   sistema so teria autenticacao, e qualquer pessoa logada poderia sacar de qualquer conta. Seria o
   minimo para cumprir o requisito, mas nao permitiria implementar autorizacao de verdade.
2. **Id da conta + senha** - cada conta e uma credencial. Rejeitado: uma pessoa com contas em
   agencias diferentes precisaria de um login por conta, e a transferencia ficaria estranha (o token
   valeria para uma conta so).
3. **Usuario dono de contas** (escolhido) - modela o banco como ele funciona de fato: uma pessoa,
   varias contas, possivelmente em agencias diferentes.

O modelo escolhido tambem exercita melhor o proprio conceito de particao: a usuaria `ana` e dona das
contas 0 e 3, ambas na Agencia 0, enquanto seus pares tem contas em outras agencias - e a claim
`contas` viaja no token, entao **qualquer** agencia consegue decidir sobre autorizacao sem consultar
nenhuma base central. Isso e coerente com o argumento de escalabilidade da questao 11.3.2.

As senhas nao sao guardadas em texto puro: `config.py` armazena SHA-256. Em producao usaria bcrypt
ou Argon2 (com salt e custo configuravel); SHA-256 puro foi suficiente aqui porque o foco do sprint
e o mecanismo de token, nao o armazenamento de credenciais.

**Expiracao: 15 minutos.** Curta o bastante para limitar a janela de uso de um token vazado (nao ha
revogacao possivel, conforme discutido em 11.3.2), e longa o bastante para uma sessao de uso normal.
Configuravel por `EXPIRACAO_TOKEN_MINUTOS`. Para gerar a evidencia do cenario de token expirado sem
esperar 15 minutos, ha o script `gerar_token_expirado.py`, que emite um token ja vencido usando a
mesma chave - preferi um script separado a colocar um atalho de teste dentro da API.

### Tratamento da chamada interna entre agencias (Parte F, requisito 5)

**Decisao:** a rota `creditar-remoto` **e protegida**, mas por uma credencial de tipo diferente. A
agencia de origem emite um **token de servico** de vida curta (30 segundos) e o envia no
`Authorization`. A rota so aceita tokens com `"tipo": "servico"`, e rejeita tokens de usuario com 401.

**Justificativa.** Havia tres caminhos:

1. **Deixar a rota aberta**, tratando a rede interna como confiavel. Rejeitado: seria um endpoint sem
   autenticacao capaz de creditar qualquer conta com qualquer valor. "Esta na rede interna" nao e
   controle de acesso - e exatamente o tipo de suposicao que a arquitetura de confianca zero abandonou.
   Alem disso, contradiz o requisito 3 da Parte F, que manda proteger tudo que modifica contas.
2. **Repassar o token do usuario** que iniciou a transferencia. Rejeitado por dois motivos. Semantico:
   quem chama `creditar-remoto` **nao e** a usuaria Ana, e a Agencia 0 - e o destinatario do credito
   normalmente nem pertence a ela, entao a claim `contas` do token dela nao autoriza nada util ali.
   Pratico: amarraria uma operacao interna do sistema ao ciclo de vida da sessao de uma pessoa, e
   propagaria credencial de usuario entre servicos, ampliando o estrago de um vazamento.
3. **Token de servico proprio** (escolhido). Cada agencia se identifica como `agencia-N`, com
   `"tipo": "servico"`. A distincao de tipo importa: impede tanto que um usuario chame a rota interna
   diretamente quanto que um token de servico seja usado para operar contas pela API publica. A
   validade de 30 segundos cobre a duracao de uma unica chamada - se vazar, e praticamente inutil.

O log registra qual agencia fez a chamada (campo `chamadaPor`), o que deixa rastro de autoria na
linha do tempo:

```json
{"tipo": "TRANSFERENCIA_CREDITO_REMOTO", "timestampLamport": 9,
 "detalhes": {"idConta": 1, "valor": 30.0, "origemAgencia": 0,
 "timestampRecebido": 8, "chamadaPor": "agencia-0"}}
```

**Limitacao assumida:** como a chave secreta e compartilhada pelas 3 agencias, qualquer uma delas
pode emitir um token se passando por outra. Para este sprint e aceitavel - as 3 agencias sao o mesmo
codigo, sob o mesmo controle. Um sistema real usaria uma chave por agencia com assinatura assimetrica,
de forma que a Agencia 1 pudesse verificar a assinatura da Agencia 0 sem ser capaz de produzi-la.

### Escolha do framework de frontend (Parte G)

**Decisao:** Vite + React + TypeScript.

**Justificativa.** O requisito de plataforma era apenas "web". Escolhi React por familiaridade e
Vite por ser o build mais leve para uma aplicacao de tela unica, sem o peso de SSR ou roteamento de
servidor que nao teriam uso aqui. TypeScript entrou porque a unidade trata de arquitetura em
camadas, e tipos explicitos (`Conta`, `RespostaLogin`, `ResultadoTransferencia`) tornam a fronteira
entre Model e View verificavel pelo compilador em vez de ser so convencao de pasta.

Considerei HTML/CSS/JS puro, que teria zero dependencias, mas o tratamento de erro exigido pelo
requisito 5 e a troca de agencia do requisito 6 pedem estado de interface que ficaria verboso de
manter na mao.

O frontend nao sabe distinguir transferencia local de transferencia entre agencias - envia o pedido
para a agencia de origem e exibe o que o backend responde, o que respeita o requisito 4. Ele calcula
`id % 3` apenas para **orientar** quem usa a tela sobre qual agencia e dona de cada conta; a decisao
real continua sendo do backend.
