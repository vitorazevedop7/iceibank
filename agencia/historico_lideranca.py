"""Sprint 3, Parte C - historico de liderancas reconstruido a partir dos logs.

Filtra os eventos de eleicao (Bully) dos logs .jsonl das 3 agencias e mostra:

1. todos os eventos de eleicao, em ordem de hora de parede;
2. a linha do tempo de lideres (cada TORNOU_LIDER);
3. quantas vezes a lideranca trocou de maos e quanto trafego de eleicao houve;
4. a lider que cada agencia conhecia no fim do log (para conferir o consenso).

A hora de parede so ordena a leitura; o vetor de cada evento vai junto para quem
quiser conferir a causalidade (como no mesclar_logs.py).

Uso:
    python historico_lideranca.py                 # todo o log
    python historico_lideranca.py --so-lideres    # sem a lista completa de eventos
    python historico_lideranca.py --desde 2026-11-15T18:00

Dica: para uma demonstracao limpa, apague os logs antigos antes de subir as
agencias (rm data/*.jsonl), ja que os arquivos acumulam execucoes anteriores.
"""

import argparse
import json
import os
from collections import Counter
from datetime import datetime

PASTA_DADOS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "data")

TIPOS_BULLY = (
    "ELEICAO_INICIADA",
    "ELEICAO_RECEBIDA",
    "TORNOU_LIDER",
    "LIDER_ANUNCIADO",
    "LIDER_NAO_RESPONDEU",
)


def carregar_eventos_bully() -> list[dict]:
    eventos = []
    if not os.path.isdir(PASTA_DADOS):
        return eventos
    for arquivo in sorted(os.listdir(PASTA_DADOS)):
        if not arquivo.endswith(".jsonl"):
            continue
        with open(os.path.join(PASTA_DADOS, arquivo), encoding="utf-8") as f:
            for linha in f:
                linha = linha.strip()
                if not linha:
                    continue
                evento = json.loads(linha)
                if evento.get("tipo") in TIPOS_BULLY:
                    eventos.append(evento)
    eventos.sort(key=lambda e: e["horaParede"])
    return eventos


def hora(evento: dict) -> str:
    """Hora de parede no fuso local, com milissegundos (a tempestade e rapida)."""
    instante = datetime.fromisoformat(evento["horaParede"]).astimezone()
    return instante.strftime("%d/%m %H:%M:%S.%f")[:-3]


def vetor(evento: dict) -> str:
    return "[" + ",".join(str(v) for v in evento.get("timestampVetorial", [])) + "]"


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--so-lideres", action="store_true", help="omite a lista de eventos")
    parser.add_argument(
        "--desde", help="so eventos a partir deste instante local (ISO, ex.: 2026-11-15T18:00)"
    )
    args = parser.parse_args()

    eventos = carregar_eventos_bully()
    if args.desde:
        inicio = datetime.fromisoformat(args.desde)
        if inicio.tzinfo is None:
            inicio = inicio.astimezone()  # interpreta no fuso local
        eventos = [
            e for e in eventos if datetime.fromisoformat(e["horaParede"]) >= inicio
        ]

    if not eventos:
        print(f"Nenhum evento de eleicao em {PASTA_DADOS}. Suba as agencias primeiro.")
        return

    if not args.so_lideres:
        print("=== Historico de eventos de eleicao ===")
        for e in eventos:
            print(
                f"({hora(e)}) [{e['agencia']}] {vetor(e):<12} {e['tipo']:<20} "
                f"{json.dumps(e['detalhes'], ensure_ascii=False)}"
            )

    print("\n=== Linha do tempo de lideres ===")
    tornou_lider = [e for e in eventos if e["tipo"] == "TORNOU_LIDER"]
    trocas = 0
    lider_anterior = None
    for e in tornou_lider:
        lider = e["detalhes"]["idAgencia"]
        marca = ""
        if lider_anterior is not None and lider != lider_anterior:
            trocas += 1
            marca = f"   (troca: Agencia {lider_anterior} -> Agencia {lider})"
        elif lider == lider_anterior:
            marca = "   (reafirmada)"
        print(f"A partir de {hora(e)}: Agencia {lider} e a lider{marca}")
        lider_anterior = lider

    quedas = [e for e in eventos if e["tipo"] == "LIDER_NAO_RESPONDEU"]
    print("\n=== Resumo ===")
    print(f"Declaracoes TORNOU_LIDER: {len(tornou_lider)}")
    print(f"Trocas de lideranca:      {trocas}")
    print(f"Quedas de lider detectadas pelo heartbeat: {len(quedas)}")
    contagem = Counter(e["tipo"] for e in eventos)
    print(
        "Mensagens de eleicao: "
        f"{contagem['ELEICAO_INICIADA']} iniciadas, {contagem['ELEICAO_RECEBIDA']} recebidas, "
        f"{contagem['LIDER_ANUNCIADO']} anuncios recebidos"
    )

    # Ultima lider que cada agencia conheceu no log (por TORNOU_LIDER ou anuncio).
    conhecida: dict[str, tuple[str, int]] = {}
    for e in eventos:
        if e["tipo"] == "TORNOU_LIDER":
            conhecida[e["agencia"]] = (hora(e), e["detalhes"]["idAgencia"])
        elif e["tipo"] == "LIDER_ANUNCIADO":
            conhecida[e["agencia"]] = (hora(e), e["detalhes"]["liderId"])
        elif e["tipo"] == "LIDER_NAO_RESPONDEU":
            conhecida[e["agencia"]] = (hora(e), None)
    print("\n=== Ultima lider conhecida por agencia ===")
    for agencia in sorted(conhecida):
        quando, lider = conhecida[agencia]
        texto = f"Agencia {lider}" if lider is not None else "nenhuma (eleicao em curso)"
        print(f"{agencia}: {texto}  (desde {quando})")


if __name__ == "__main__":
    main()
