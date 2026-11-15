#!/usr/bin/env bash
# Captura automatica das evidencias de BACKEND do Sprint 3 (macOS).
#
# Mesmo esquema do capturar-evidencias-sprint2.sh: sobe as 3 agencias, executa o
# cenario e tira o print da tela inteira, com a data visivel. Nao mexa no
# computador enquanto ele roda. Os prints do app Flutter (app-*.png) sao feitos a
# mao, com o emulador/celular (ver app_mobile/README.md).
#
# Uso:
#   cd iceibank/agencia
#   source venv/bin/activate
#   ./capturar-evidencias-sprint3.sh eleicao     # eleicao-inicial.png
#   ./capturar-evidencias-sprint3.sh failover    # failover.png
#   ./capturar-evidencias-sprint3.sh historico   # historico-lideranca.png
#   ./capturar-evidencias-sprint3.sh conflito    # conflito-sincronizacao.png
#
# Requer RABBITMQ_URL em agencia/.env (ou no terminal).

set -u

if ! command -v screencapture > /dev/null; then
  echo "ERRO: 'screencapture' nao encontrado. Este script e para macOS."
  exit 1
fi

CENARIO="${1:-}"
if [ -z "$CENARIO" ]; then
  echo "Uso: ./capturar-evidencias-sprint3.sh eleicao|failover|historico|conflito"
  exit 1
fi

EVID="../evidencias/sprint3"
LOGS="$(pwd)/.logs-execucao"
PORTA_BASE=$((4000 + ${OFFSET:-0}))
url() { echo "http://localhost:$((PORTA_BASE + $1))"; }

mkdir -p "$EVID" "$LOGS"

azul()  { printf '\n\033[1;34m%s\033[0m\n' "$1"; }
verde() { printf '\033[0;32m%s\033[0m\n' "$1"; }
ama()   { printf '\033[0;33m%s\033[0m\n' "$1"; }
passo() { printf '\n\033[1;36m%s\033[0m\n' "$1"; }

etapa() {
  clear
  azul "=================================================================="
  azul " ICEIBank - Sprint 3 | $1"
  printf '   '; date
  azul "=================================================================="
}

capturar() {
  sleep 1.2
  screencapture -x "$EVID/$1"
  verde ">> evidencia salva: evidencias/sprint3/$1"
  sleep 0.8
}

subir_agencia() {
  AGENCIA_ID=$1 OFFSET=${OFFSET:-0} nohup python -m src.main \
    > "$LOGS/agencia-$1.log" 2>&1 &
  echo $! > "$LOGS/agencia-$1.pid"
  disown
}

derrubar_agencia() {
  if [ -f "$LOGS/agencia-$1.pid" ]; then
    kill -9 "$(cat "$LOGS/agencia-$1.pid")" 2>/dev/null
    rm -f "$LOGS/agencia-$1.pid"
  fi
}

derrubar_tudo() { for id in 0 1 2; do derrubar_agencia $id; done; }
trap derrubar_tudo EXIT

esperar_agencia() {
  for _ in $(seq 1 30); do
    curl -s --max-time 1 "$(url "$1")/status" > /dev/null && return 0
    sleep 0.5
  done
  echo "ERRO: Agencia $1 nao subiu. Veja $LOGS/agencia-$1.log"
  exit 1
}

consultar_lideres() {
  for id in "$@"; do
    printf '   $ curl %s/bully/lider  -> ' "$(url "$id")"
    curl -s --max-time 2 "$(url "$id")/bully/lider" || printf 'sem resposta (fora do ar)'
    echo
  done
}

eventos_bully() {
  grep -hE "ELEICAO_|TORNOU_LIDER|LIDER_ANUNCIADO|LIDER_NAO_RESPONDEU" "$@" | cut -c1-120 | sed 's/^/     /'
}

token_de() {
  curl -s -X POST "$(url 0)/auth/login" -H 'Content-Type: application/json' \
    -d "{\"usuario\":\"$1\",\"senha\":\"senha123\"}" \
    | python -c 'import sys,json; print(json.load(sys.stdin)["access_token"])'
}

preparar() {
  clear
  azul "=================================================================="
  azul " Captura automatica das evidencias do ICEIBank - Sprint 3"
  azul "=================================================================="
  echo
  ama "As agencias que estiverem rodando serao encerradas; o script sobe as suas."
  ama "Deixe esta janela visivel e nao mexa no computador ate o fim."
  echo
  read -r -p "Enter para comecar (Ctrl+C para cancelar) " _
  pkill -f "python -m src.main" 2>/dev/null
  sleep 1
  rm -f data/*.jsonl
}

subir_as_tres_juntas() {
  # As 3 ao mesmo tempo, para provocar a "tempestade" de eleicoes da subida.
  for id in 0 1 2; do subir_agencia $id; done
  for id in 0 1 2; do esperar_agencia $id; done
  sleep 3
}

# ==========================================================================
cenario_eleicao() {
  subir_as_tres_juntas
  etapa "Parte A - eleicao inicial (Bully)"
  echo "As 3 agencias subiram juntas. Cada uma iniciou a propria eleicao."
  passo "1) Quem cada agencia considera lider?"
  consultar_lideres 0 1 2
  passo "2) Eventos de eleicao nos logs das agencias (a tempestade da subida)"
  eventos_bully "$LOGS"/agencia-*.log
  echo
  ama "As 3 concordam: vence a agencia de maior id entre as ativas (2)."
  capturar "eleicao-inicial.png"
}

cenario_failover() {
  subir_as_tres_juntas
  etapa "Parte B - failover automatico (heartbeat)"
  passo "1) Antes: as 3 no ar"
  consultar_lideres 0 1 2
  passo "2) Derrubando a lider (Agencia 2, kill -9) as $(date +%H:%M:%S)"
  derrubar_agencia 2
  echo "   aguardando o heartbeat (3s) + timeout (1s) + eleicao..."
  sleep 6
  passo "3) Depois: consultando as 2 que sobraram as $(date +%H:%M:%S)"
  consultar_lideres 0 1 2
  passo "4) O que o heartbeat registrou nas agencias 0 e 1"
  grep -hE "LIDER_NAO_RESPONDEU|TORNOU_LIDER|LIDER_ANUNCIADO" \
    "$LOGS/agencia-0.log" "$LOGS/agencia-1.log" | tail -n 6 | cut -c1-120 | sed 's/^/     /'
  echo
  ama "Ninguem chamou nada a mao: a nova lider (1) foi eleita sozinha."
  capturar "failover.png"
}

cenario_historico() {
  subir_as_tres_juntas
  derrubar_agencia 2
  sleep 6
  subir_agencia 2
  esperar_agencia 2
  sleep 3
  etapa "Parte C - historico de liderancas"
  echo "Cenario: subida das 3 -> queda da Agencia 2 -> Agencia 2 volta."
  echo "\$ python historico_lideranca.py"
  python historico_lideranca.py | tail -n 32
  capturar "historico-lideranca.png"
}

cenario_conflito() {
  subir_as_tres_juntas
  A0=$(url 0)
  TA=$(token_de ana)
  curl -s -o /dev/null -X POST "$A0/contas" -H "Authorization: Bearer $TA" \
    -H 'Content-Type: application/json' -d '{"id":0,"nomeAluno":"Ana","saldoInicial":100}'

  etapa "Parte E - sincronizacao offline-first com deteccao de conflito"
  passo "1) App le a conta 0 e guarda o vetorAtual"
  LEITURA=$(curl -s "$A0/contas/0" -H "Authorization: Bearer $TA")
  echo "   GET /contas/0 -> $LEITURA"
  VETOR=$(echo "$LEITURA" | python -c 'import sys,json; print(json.load(sys.stdin)["vetorAtual"])')

  passo "2) Enquanto o app esta offline, um deposito de R\$25 chega por outro caminho"
  curl -s -X POST "$A0/contas/0/depositar" -H "Authorization: Bearer $TA" \
    -H 'Content-Type: application/json' -d '{"valor":25}' -w '   [HTTP %{http_code}]\n' | sed 's/^/   /'

  passo "3) App sincroniza um saque de R\$10 com o vetor antigo $VETOR"
  RESPOSTA=$(curl -s -X POST "$A0/contas/0/sincronizar" -H "Authorization: Bearer $TA" \
    -H 'Content-Type: application/json' -H 'Idempotency-Key: demo-1' \
    -d "{\"tipo\":\"SAQUE\",\"valor\":10,\"vetorConhecido\":$VETOR}" -w '\n%{http_code}')
  echo "$RESPOSTA" | head -n 1 | python -m json.tool | sed 's/^/   /'
  echo "   [HTTP $(echo "$RESPOSTA" | tail -n 1)]"
  NOVO=$(echo "$RESPOSTA" | head -n 1 | python -c 'import sys,json; print(json.load(sys.stdin)["detail"]["vetorAtual"])')

  passo "4) Nova tentativa com o vetorAtual devolvido no conflito $NOVO"
  curl -s -X POST "$A0/contas/0/sincronizar" -H "Authorization: Bearer $TA" \
    -H 'Content-Type: application/json' -H 'Idempotency-Key: demo-2' \
    -d "{\"tipo\":\"SAQUE\",\"valor\":10,\"vetorConhecido\":$NOVO}" -w '\n   [HTTP %{http_code}]\n' | sed 's/^/   /'
  capturar "conflito-sincronizacao.png"
}

case "$CENARIO" in
  eleicao) preparar; cenario_eleicao ;;
  failover) preparar; cenario_failover ;;
  historico) preparar; cenario_historico ;;
  conflito) preparar; cenario_conflito ;;
  *) echo "Cenario desconhecido: $CENARIO"; exit 1 ;;
esac

echo
verde "Concluido. As agencias abertas por este script serao encerradas agora."
