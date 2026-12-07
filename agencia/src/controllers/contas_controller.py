"""Parte C - controller de contas: criar, consultar, depositar e sacar.

Toda operacao que altera ou cria estado gera um evento local no relogio vetorial
(regra 1) e e registrada no log da agencia.
"""

from fastapi import HTTPException, status

from src import config
from src.auth import exigir_dono_da_conta
from src.controllers import transferencias_controller
from src.controllers.transferencias_controller import _EM_ANDAMENTO
from src.models import (
    Conta,
    CriarContaRequest,
    SincronizarRequest,
    TransferenciaRequest,
    ValorRequest,
)
from src.services.relogio_vetorial import IGUAIS, comparar_vetores
from src.services.saldo import saldo_disponivel


def _conta_ou_404(estado, id_conta: int) -> Conta:
    conta = estado.contas.get(id_conta)
    if conta is None:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail={"erro": f"Conta {id_conta} nao encontrada nesta agencia."},
        )
    return conta


async def criar_conta(dados: CriarContaRequest, estado, usuario: dict) -> dict:
    exigir_dono_da_conta(usuario, dados.id)

    # Particionamento: a agencia recusa operar contas que nao sao suas.
    if config.agencia_responsavel(dados.id) != estado.id_agencia:
        dona = config.agencia_responsavel(dados.id)
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail={
                "erro": f"Conta {dados.id} nao pertence a esta agencia. "
                f"Responsavel: Agencia {dona} ({config.url_da_agencia(dona)})."
            },
        )

    if dados.id in estado.contas:
        raise HTTPException(
            status_code=status.HTTP_409_CONFLICT,
            detail={"erro": f"Conta {dados.id} ja existe."},
        )

    estado.contas[dados.id] = Conta(
        id=dados.id, nome_aluno=dados.nomeAluno, saldo=dados.saldoInicial
    )
    estado.persistencia.salvar()
    ts = await estado.relogio.evento_local()
    estado.registro.registrar(
        "CRIAR_CONTA",
        ts,
        {"id": dados.id, "nomeAluno": dados.nomeAluno, "saldoInicial": dados.saldoInicial},
    )
    return estado.contas[dados.id].para_dict()


async def consultar_saldo(id_conta: int, estado, usuario: dict) -> dict:
    exigir_dono_da_conta(usuario, id_conta)
    conta = _conta_ou_404(estado, id_conta)
    # Sprint 3: o vetor atual vai junto. O app guarda esse vetor e o devolve ao
    # sincronizar uma operacao feita offline (ver sincronizar_operacao_pendente).
    return {**conta.para_dict(), "vetorAtual": await estado.relogio.valor_atual()}


async def depositar(id_conta: int, dados: ValorRequest, estado, usuario: dict) -> dict:
    exigir_dono_da_conta(usuario, id_conta)
    conta = _conta_ou_404(estado, id_conta)

    conta.saldo += dados.valor
    estado.persistencia.salvar()
    ts = await estado.relogio.evento_local()
    estado.registro.registrar(
        "DEPOSITO", ts, {"id": id_conta, "valor": dados.valor, "novoSaldo": conta.saldo}
    )
    return conta.para_dict()


async def sacar(id_conta: int, dados: ValorRequest, estado, usuario: dict) -> dict:
    exigir_dono_da_conta(usuario, id_conta)
    conta = _conta_ou_404(estado, id_conta)

    # Sprint 4: o que pode ser sacado e o saldo DISPONIVEL. O valor reservado por
    # uma transacao 2PC em andamento (ou "em duvida") continua no saldo, mas esta
    # prometido ao coordenador e nao pode ser gasto.
    if saldo_disponivel(conta) < dados.valor:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail={
                "erro": f"Saldo insuficiente. Disponivel: {saldo_disponivel(conta)} "
                f"(saldo {conta.saldo}, reservado {conta.reservado}), "
                f"valor solicitado: {dados.valor}."
            },
        )

    # Debito antes do await: nenhum ponto de suspensao entre checagem e debito.
    conta.saldo -= dados.valor
    estado.persistencia.salvar()
    ts = await estado.relogio.evento_local()
    estado.registro.registrar(
        "SAQUE", ts, {"id": id_conta, "valor": dados.valor, "novoSaldo": conta.saldo}
    )
    return conta.para_dict()


async def sincronizar_operacao_pendente(
    id_conta: int,
    dados: SincronizarRequest,
    estado,
    usuario: dict,
    chave_idempotencia: str | None,
) -> dict:
    """Sprint 3, Parte E: aplica uma operacao feita pelo app enquanto estava offline.

    O app manda o vetor que a agencia tinha na ultima vez que ele leu a conta
    (`vetorConhecido`). Se o vetor atual for IGUAL, nada aconteceu nesta agencia
    desde aquela leitura e a operacao e aplicada. Se for diferente, algo mudou
    enquanto o app estava desconectado: a agencia recusa com 409 e devolve o estado
    real da conta, para o app (ou a pessoa) decidir o que fazer.

    Idempotencia: o app manda um Idempotency-Key por operacao pendente. Se a
    resposta de uma sincronizacao bem-sucedida se perder no caminho (a rede caiu de
    novo), o app reenvia; sem a chave, o reenvio daria 409 (o vetor ja avancou com a
    propria operacao) ou, pior, aplicaria a operacao duas vezes.
    """
    exigir_dono_da_conta(usuario, id_conta)
    conta = _conta_ou_404(estado, id_conta)

    chave = f"sincronizar:{chave_idempotencia}" if chave_idempotencia else None
    if chave:
        registrado = estado.idempotencia.get(chave)
        if registrado is _EM_ANDAMENTO:
            raise HTTPException(
                status_code=status.HTTP_409_CONFLICT,
                detail={
                    "erro": "Esta operacao pendente ainda esta sendo sincronizada.",
                    "emAndamento": True,
                },
            )
        if registrado is not None:
            return {**registrado, "repetida": True}

    if dados.tipo == "TRANSFERENCIA" and dados.idDestino is None:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail={"erro": "Transferencia pendente sem idDestino."},
        )

    vetor_atual = await estado.relogio.valor_atual()
    relacao = comparar_vetores(dados.vetorConhecido, vetor_atual)

    if relacao != IGUAIS:
        # Outras operacoes aconteceram nesta agencia desde a ultima leitura do app.
        # Nao aplica cegamente: devolve o estado atual para o app decidir.
        ts = await estado.relogio.evento_local()
        estado.registro.registrar(
            "SINCRONIZACAO_CONFLITO",
            ts,
            {
                "id": id_conta,
                "tipo": dados.tipo,
                "valor": dados.valor,
                "vetorConhecido": dados.vetorConhecido,
                "vetorAtual": vetor_atual,
                "relacao": relacao,
            },
        )
        raise HTTPException(
            status_code=status.HTTP_409_CONFLICT,
            detail={
                "erro": "Conflito detectado: o estado da conta mudou desde a ultima "
                "sincronizacao do app.",
                "vetorConhecido": dados.vetorConhecido,
                # O vetor de ANTES do evento de conflito acima: e o estado que o app
                # deve passar a conhecer. Registrar o conflito tambem avanca o
                # relogio; por isso devolvemos o vetor depois dele, senao a nova
                # tentativa do app daria conflito com o proprio registro.
                "vetorAtual": ts,
                "relacao": relacao,
                "contaAtual": conta.para_dict(),
            },
        )

    # Daqui ate a alteracao do saldo nao ha nenhum `await`: no event loop, nenhuma
    # outra requisicao (nem o consumidor do RabbitMQ) consegue intercalar entre a
    # comparacao de vetores e a aplicacao da operacao.
    if chave:
        estado.idempotencia[chave] = _EM_ANDAMENTO
    try:
        if dados.tipo == "TRANSFERENCIA":
            resultado_transferencia = await transferencias_controller.executar_transferencia(
                TransferenciaRequest(
                    idOrigem=id_conta, idDestino=dados.idDestino, valor=dados.valor
                ),
                estado,
            )
            vetor_final = resultado_transferencia["timestampVetorial"]
            extra = {"transferencia": resultado_transferencia}
        else:
            if dados.tipo == "SAQUE" and saldo_disponivel(conta) < dados.valor:
                raise HTTPException(
                    status_code=status.HTTP_400_BAD_REQUEST,
                    detail={
                        "erro": f"Saldo insuficiente. Disponivel: {saldo_disponivel(conta)}, "
                        f"valor solicitado: {dados.valor}.",
                        "contaAtual": conta.para_dict(),
                    },
                )
            conta.saldo += dados.valor if dados.tipo == "DEPOSITO" else -dados.valor
            estado.persistencia.salvar()
            vetor_final = await estado.relogio.evento_local()
            extra = {}
    except Exception:
        if chave:
            estado.idempotencia.pop(chave, None)
        raise

    estado.registro.registrar(
        "SINCRONIZACAO_OFFLINE",
        vetor_final,
        {
            "id": id_conta,
            "tipo": dados.tipo,
            "valor": dados.valor,
            "idDestino": dados.idDestino,
            "vetorConhecido": dados.vetorConhecido,
            "novoSaldo": conta.saldo,
        },
    )

    # `vetorAtual` e o vetor do PROPRIO evento desta operacao, nao uma leitura nova
    # do relogio: se outra operacao acontecesse logo depois, uma leitura nova a
    # incluiria e o app deixaria de detectar esse conflito na proxima sincronizacao.
    resultado = {
        "resultado": "APLICADA",
        "tipo": dados.tipo,
        "conta": conta.para_dict(),
        "vetorAtual": vetor_final,
        **extra,
    }
    if chave:
        estado.idempotencia[chave] = resultado
    return resultado


async def status_agencia(estado) -> dict:
    """Rota utilitaria: identidade da agencia, relogio atual e contas sob sua guarda."""
    return {
        "agencia": estado.id_agencia,
        "relogioVetorial": await estado.relogio.valor_atual(),
        "quantidadeContas": len(estado.contas),
        "contas": sorted(estado.contas.keys()),
    }
