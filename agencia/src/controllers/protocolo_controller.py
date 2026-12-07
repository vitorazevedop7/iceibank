"""Sprint 4 - controller das rotas internas do 2PC (chamadas so por outras agencias).

As rotas do Bully continuam em routes.py, como no Sprint 3; aqui ficam as do
protocolo de transacao distribuida. Todas exigem o token interno.
"""

from fastapi.responses import JSONResponse

from src.models import DecidirRequest, PrepararRequest


async def preparar(dados: PrepararRequest, estado) -> dict:
    return await estado.participante.preparar(
        dados.txId, dados.operacao.model_dump(), dados.coordenador, dados.vetorEnvio
    )


async def decidir(dados: DecidirRequest, estado):
    resultado = await estado.participante.decidir(dados.txId, dados.decisao, dados.vetorEnvio)
    return JSONResponse(status_code=409 if "erro" in resultado else 200, content=resultado)


async def transacoes(estado) -> dict:
    """Tudo que esta agencia sabe sobre transacoes 2PC (usado pelo transacoes.py)."""
    persistencia = estado.persistencia
    return {
        "agencia": estado.id_agencia,
        "liderAtual": estado.bully.obter_lider_atual(),
        "coordenacoes": list(persistencia.coordenacoes.values()),
        "participacoes": list(persistencia.participacoes.values()),
        "contas": [c.para_dict() for c in persistencia.contas.values()],
        "vetor": await estado.relogio.valor_atual(),
    }
