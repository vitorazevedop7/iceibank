"""Sprint 4, Parte D - injecao de falhas reproduzivel.

Derruba o processo (os._exit(1)) quando a variavel FALHA_2PC tem o nome do ponto
do protocolo em que a execucao esta. Dispara UMA unica vez: um arquivo marcador no
DATA_DIR impede que a agencia caia de novo toda vez que o Docker a reiniciar (o
que causaria um loop de quedas).

Pontos disponiveis:
    participante-apos-votar        gravou a promessa (voto SIM), antes de responder
    participante-antes-de-aplicar  recebeu a decisao, antes de aplica-la
    coordenador-antes-de-decidir   terminou a fase 1, antes de gravar a decisao
    coordenador-apos-decidir       gravou a decisao, antes de entrega-la

Para repetir um cenario, apague o marcador:
    docker compose exec agencia-0 sh -c "rm -f /dados/falha-*"

os._exit (e nao sys.exit) de proposito: sys.exit levanta uma excecao que o FastAPI
captura e transforma em resposta 500; os._exit encerra o processo na hora, sem
rodar finally nem responder nada - como uma queda de verdade.
"""

import os
import sys
from datetime import datetime, timezone

from src import config


def falhar(ponto: str) -> None:
    if os.getenv("FALHA_2PC", "") != ponto:
        return
    id_agencia = os.getenv("AGENCIA_ID", "0")
    marcador = os.path.join(config.DATA_DIR, f"falha-{id_agencia}-{ponto}.consumida")
    if os.path.exists(marcador):
        return
    with open(marcador, "w", encoding="utf-8") as arquivo:
        arquivo.write(datetime.now(timezone.utc).isoformat())
    print(f"[FALHA INJETADA] {ponto}: derrubando a agencia {id_agencia} agora", flush=True)
    sys.stderr.flush()
    os._exit(1)
