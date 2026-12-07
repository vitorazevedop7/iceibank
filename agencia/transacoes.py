"""Sprint 4, Parte E - estado das transacoes 2PC em cada agencia.

Consulta GET /2pc/transacoes das 3 agencias e mostra, para cada uma, as
transacoes que ela coordena e das quais participa, em que estado estao, e as
contas com saldo e reserva. No fim, confere o invariante: soma dos saldos e total
reservado.

Uso (PowerShell, na pasta agencia, com as agencias no ar - docker compose):
    $env:TOKEN_INTERNO = "troque-este-segredo"; python transacoes.py
Sem TOKEN_INTERNO no ambiente, le o valor do .env da raiz do repositorio.
Use --todas para listar tambem as transacoes ja concluidas (por padrao, as
concluidas aparecem so como contagem).
"""

import json
import os
import sys
import urllib.error
import urllib.request
from pathlib import Path

from src import config


def token_interno() -> str:
    if config.TOKEN_INTERNO:
        return config.TOKEN_INTERNO
    env = Path(__file__).resolve().parent.parent / ".env"
    if env.exists():
        for linha in env.read_text(encoding="utf-8").splitlines():
            if linha.startswith("TOKEN_INTERNO="):
                return linha.split("=", 1)[1].strip()
    return ""


def consultar(url: str, token: str) -> dict:
    pedido = urllib.request.Request(f"{url}/2pc/transacoes", headers={"x-token-interno": token})
    with urllib.request.urlopen(pedido, timeout=2) as resposta:
        return json.load(resposta)


def main() -> None:
    todas = "--todas" in sys.argv
    token = token_interno()
    soma = reservado = 0.0
    alguma_fora = False
    for agencia in config.AGENCIAS:
        print(f"\n=== Agencia {agencia['id']} ({agencia['url']}) ===")
        try:
            dados = consultar(agencia["url"], token)
        except urllib.error.HTTPError as erro:
            print(f"  resposta {erro.code} (token interno correto?)")
            alguma_fora = True
            continue
        except (urllib.error.URLError, OSError):
            print("  fora do ar")
            alguma_fora = True
            continue

        lider = dados.get("liderAtual")
        print(f"  lider conhecida: {lider}   vetor: {dados['vetor']}")
        concluidas = 0
        for c in dados["coordenacoes"]:
            if c["estado"] == "CONCLUIDA" and not todas:
                concluidas += 1
                continue
            pend = [p["agencia"] for p in c["participantes"] if not p["confirmou"]]
            extra = f"  aguardando confirmacao de {pend}" if c["estado"] == "DECIDIDA" and pend else ""
            print(f"  [coordenador]  {c['txId'][:8]}  {c['idOrigem']}->{c['idDestino']} valor {c['valor']}"
                  f"  estado={c['estado']}  decisao={c['decisao']}{extra}")
        if concluidas:
            print(f"  [coordenador]  + {concluidas} transacao(oes) CONCLUIDA(s) (use --todas)")
        finais = 0
        for p in dados["participacoes"]:
            if p["estado"] != "PREPARADO" and not todas:
                finais += 1
                continue
            op = p["operacao"]
            aviso = "   <- EM DUVIDA" if p["estado"] == "PREPARADO" else ""
            print(f"  [participante] {p['txId'][:8]}  {op['tipo']} conta {op['idConta']} valor {op['valor']}"
                  f"  estado={p['estado']}{aviso}")
        if finais:
            print(f"  [participante] + {finais} participacao(oes) ja COMMITADA(s)/ABORTADA(s) (use --todas)")
        if not dados["coordenacoes"] and not dados["participacoes"]:
            print("  (nenhuma transacao)")
        for conta in dados["contas"]:
            print(f"  conta {conta['id']}: saldo {conta['saldo']}  reservado {conta['reservado']}"
                  f"  disponivel {conta['disponivel']}")
            soma += conta["saldo"]
            reservado += conta["reservado"]

    print(f"\nInvariante: soma dos saldos = {soma}   total reservado = {reservado}"
          + ("   (incompleto: alguma agencia fora do ar)" if alguma_fora else ""))


if __name__ == "__main__":
    main()
