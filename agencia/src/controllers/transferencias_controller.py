"""Parte D - controller de transferencias (local e entre agencias).

Sprint 2: a transferencia entre agencias deixou de ser uma chamada REST direta e
passou a ir pelo RabbitMQ - debitava a origem e SO DEPOIS publicava o credito. Se a
agencia caisse (ou a mensagem se perdesse) entre as duas etapas, o dinheiro saia de
uma conta e nunca chegava na outra.

Sprint 4: a transferencia passou a ser uma transacao distribuida com Two-Phase
Commit, coordenada pela lider do Bully (services/coordenador.py). O consumidor do
RabbitMQ (`processar_credito_remoto`) continua aqui para escoar creditos antigos.

Mantem a funcionalidade adicional do Sprint 1: idempotencia via cabecalho
`Idempotency-Key`, para que o reenvio de uma mesma transferencia nao aplique o
debito duas vezes.
"""

import httpx
from fastapi import HTTPException, status
from pydantic import ValidationError

from src import config
from src.auth import exigir_dono_da_conta
from src.auth.interna import cabecalhos_internos
from src.models import MensagemCredito, TransferenciaRequest

# Marcador de operacao ainda em andamento no cache de idempotencia.
_EM_ANDAMENTO = object()


async def transferir(
    dados: TransferenciaRequest, estado, usuario: dict, chave_idempotencia: str | None
) -> dict:
    exigir_dono_da_conta(usuario, dados.idOrigem)

    # --- Funcionalidade adicional: idempotencia -----------------------------
    if chave_idempotencia:
        registrado = estado.idempotencia.get(chave_idempotencia)
        if registrado is _EM_ANDAMENTO:
            raise HTTPException(
                status_code=status.HTTP_409_CONFLICT,
                detail={
                    "erro": "Uma transferencia com esta Idempotency-Key ainda esta em andamento."
                },
            )
        if registrado is not None:
            ts = await estado.relogio.evento_local()
            estado.registro.registrar(
                "TRANSFERENCIA_REPETIDA_IGNORADA",
                ts,
                {
                    "chaveIdempotencia": chave_idempotencia,
                    "idOrigem": dados.idOrigem,
                    "idDestino": dados.idDestino,
                    "valor": dados.valor,
                },
            )
            return {**registrado, "repetida": True}
        estado.idempotencia[chave_idempotencia] = _EM_ANDAMENTO

    try:
        resultado = await executar_transferencia(dados, estado)
    except Exception:
        # Falhou: libera a chave para que o cliente possa tentar de novo.
        if chave_idempotencia:
            estado.idempotencia.pop(chave_idempotencia, None)
        raise

    if chave_idempotencia:
        estado.idempotencia[chave_idempotencia] = resultado
    return resultado


async def executar_transferencia(dados: TransferenciaRequest, estado) -> dict:
    """Sprint 4: toda transferencia e uma transacao distribuida (2PC).

    Qualquer agencia recebe o pedido do cliente, mas quem COORDENA e sempre a lider
    eleita pelo Bully. Se esta agencia nao e a lider, encaminha o pedido a ela.

    Respostas ao cliente:
    - 200: COMMIT - debito e credito aplicados (ou garantidos pela reentrega);
    - 422: ABORT  - nada foi aplicado; `motivos` diz por que;
    - 503: sem lider ou coordenador inacessivel - nada foi aplicado, ou o proprio
           2PC resolvera sozinho (consulte o comprovante pelo txId).
    """
    if dados.idOrigem == dados.idDestino:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail={"erro": "Origem e destino devem ser diferentes."},
        )

    lider = estado.bully.obter_lider_atual()
    if lider is None:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail={"erro": "Sem lider eleita no momento. Tente novamente."},
        )

    if lider == estado.id_agencia:
        resumo = await estado.coordenador.coordenar(dados.idOrigem, dados.idDestino, dados.valor)
    else:
        resumo = await _encaminhar_para_lider(lider, dados)

    if resumo["resultado"] != "COMMIT":
        _abortada(resumo)

    agencia_destino = config.agencia_responsavel(dados.idDestino)
    escopo = (
        "local" if agencia_destino == config.agencia_responsavel(dados.idOrigem) else "entre-agencias"
    )
    saldo_origem = resumo.get("saldoOrigem")
    if saldo_origem is None and dados.idOrigem in estado.contas:
        saldo_origem = estado.contas[dados.idOrigem].saldo
    return {
        "mensagem": f"Transferencia concluida via 2PC (coordenada pela Agencia {resumo['coordenador']}).",
        "escopo": escopo,
        "agenciaDestino": agencia_destino,
        "saldoOrigem": saldo_origem if saldo_origem is not None else 0.0,
        # Vetor desta agencia DEPOIS da transacao (usado pela sincronizacao offline).
        "timestampVetorial": await estado.relogio.valor_atual(),
        **resumo,
    }


def _abortada(resumo: dict) -> None:
    motivos = "; ".join(m for m in resumo.get("motivos", []) if m) or "voto NAO"
    raise HTTPException(
        status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
        detail={"erro": f"Transferencia abortada (2PC): {motivos}", **resumo},
    )


async def _encaminhar_para_lider(lider: int, dados: TransferenciaRequest) -> dict:
    url = config.url_da_agencia(lider)
    try:
        async with httpx.AsyncClient(timeout=15, headers=cabecalhos_internos()) as cliente:
            resposta = await cliente.post(f"{url}/2pc/coordenar", json=dados.model_dump())
    except httpx.HTTPError:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail={
                "erro": "Coordenador indisponivel. Se a transacao chegou a ser decidida, "
                "o 2PC a completara sozinho; senao, nada foi aplicado. Tente novamente."
            },
        )
    corpo = resposta.json() if resposta.content else {}
    if resposta.status_code == 200:
        return corpo
    if resposta.status_code == 422 and isinstance(corpo.get("detail"), dict) and "resultado" in corpo["detail"]:
        return corpo["detail"]
    if resposta.status_code == 409:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail={"erro": "A lideranca esta mudando. Nada foi aplicado; tente novamente."},
        )
    raise HTTPException(status_code=resposta.status_code, detail=corpo.get("detail", corpo))


async def coordenar_a_requisicao(dados: TransferenciaRequest, estado) -> dict:
    """Rota interna: outra agencia pede para esta lider coordenar."""
    if estado.bully.obter_lider_atual() != estado.id_agencia:
        raise HTTPException(
            status_code=status.HTTP_409_CONFLICT,
            detail={"erro": "Esta agencia nao e a lider."},
        )
    resumo = await estado.coordenador.coordenar(dados.idOrigem, dados.idDestino, dados.valor)
    if resumo["resultado"] != "COMMIT":
        _abortada(resumo)
    return resumo


class CreditoNaoAplicado(Exception):
    """O credito chegou pela fila mas nao pode ser aplicado nesta agencia.

    Levantar esta excecao faz o consumidor rejeitar a mensagem (ver
    services/mensageria.py): na primeira vez ela volta para a fila para uma nova
    tentativa; na segunda, o RabbitMQ a desvia para a fila-mortas.
    """


async def processar_credito_remoto(corpo: dict, estado, reentrega: bool = False) -> None:
    """Consumidor: aplica um credito publicado por outra agencia.

    Faz o papel que no Sprint 1 era da rota creditar-remoto, mas e chamado pelo
    consumidor do RabbitMQ (services/mensageria.py), nao pelo FastAPI - por isso
    nao passa por nenhuma verificacao de JWT.

    Regra 3 do relogio vetorial: o vetor local vira o maximo posicao a posicao
    entre ele e o vetor recebido, e depois a propria posicao e incrementada. Cada
    entrega (inclusive uma reentrega) e um evento de recebimento.
    """
    try:
        mensagem = MensagemCredito.model_validate(corpo)
    except ValidationError as erro:
        # Mensagem malformada: nao ha vetor confiavel para sincronizar o relogio.
        raise CreditoNaoAplicado(f"mensagem de credito invalida: {erro.error_count()} erro(s)")

    ts = await estado.relogio.ao_receber(mensagem.vetorEnvio)

    detalhes = {
        "idMensagem": mensagem.idMensagem,
        "idOrigem": mensagem.idOrigem,
        "idConta": mensagem.idConta,
        "valor": mensagem.valor,
        "origemAgencia": mensagem.origemAgencia,
        "vetorRecebido": mensagem.vetorEnvio,
    }

    conta = estado.contas.get(mensagem.idConta)
    if conta is None:
        # A mensagem chegou, mas a conta nao existe (ex.: a agencia reiniciou e
        # perdeu as contas, que vivem so em memoria). A mensageria nao perdeu
        # nada - quem falhou foi o estado da agencia. Em vez de descartar o
        # credito, a mensagem e rejeitada e acaba na fila-mortas.
        estado.registro.registrar(
            "CREDITO_REMOTO_FALHOU",
            ts,
            {
                **detalhes,
                "motivo": "conta nao encontrada",
                "tentativa": 2 if reentrega else 1,
                "destino": "fila-mortas" if reentrega else "nova tentativa",
            },
        )
        raise CreditoNaoAplicado(f"conta {mensagem.idConta} nao encontrada")

    conta.saldo += mensagem.valor
    estado.persistencia.salvar()
    estado.registro.registrar(
        "TRANSFERENCIA_CREDITO_REMOTO", ts, {**detalhes, "novoSaldo": conta.saldo}
    )
