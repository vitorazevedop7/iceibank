"""Camada de rotas (APIRouter): declara os endpoints e delega para os controllers.

Nenhuma regra de negocio mora aqui - esta camada so amarra caminho HTTP,
validacao de schema e dependencia de autenticacao ao controller correspondente.
"""

from fastapi import APIRouter, Depends, Header, Request

from src.auth import usuario_autenticado
from src.auth.interna import autenticacao_interna
from src.controllers import auth_controller, contas_controller, protocolo_controller
from src.controllers import transferencias_controller as transferencias
from src.models import (
    CriarContaRequest,
    DecidirRequest,
    LoginRequest,
    MensagemCoordenador,
    MensagemEleicao,
    PrepararRequest,
    SincronizarRequest,
    TokenResponse,
    TransferenciaRequest,
    ValorRequest,
)

router = APIRouter()


def _estado(request: Request):
    return request.app.state


# --- Parte F: autenticacao (rota publica) ----------------------------------


@router.post("/auth/login", response_model=TokenResponse, tags=["auth"])
async def rota_login(dados: LoginRequest):
    return await auth_controller.login(dados)


# --- Parte C: contas (rotas protegidas) ------------------------------------


@router.post("/contas", status_code=201, tags=["contas"])
async def rota_criar_conta(
    dados: CriarContaRequest,
    request: Request,
    usuario: dict = Depends(usuario_autenticado),
):
    return await contas_controller.criar_conta(dados, _estado(request), usuario)


@router.get("/contas/{id_conta}", tags=["contas"])
async def rota_consultar_saldo(
    id_conta: int, request: Request, usuario: dict = Depends(usuario_autenticado)
):
    return await contas_controller.consultar_saldo(id_conta, _estado(request), usuario)


@router.post("/contas/{id_conta}/depositar", tags=["contas"])
async def rota_depositar(
    id_conta: int,
    dados: ValorRequest,
    request: Request,
    usuario: dict = Depends(usuario_autenticado),
):
    return await contas_controller.depositar(id_conta, dados, _estado(request), usuario)


@router.post("/contas/{id_conta}/sacar", tags=["contas"])
async def rota_sacar(
    id_conta: int,
    dados: ValorRequest,
    request: Request,
    usuario: dict = Depends(usuario_autenticado),
):
    return await contas_controller.sacar(id_conta, dados, _estado(request), usuario)


# --- Parte D: transferencias -----------------------------------------------
#
# Sprint 2: a rota interna /contas/{id}/creditar-remoto deixou de existir. O
# credito vindo de outra agencia chega pelo RabbitMQ (ver services/mensageria.py).


@router.post("/transferencias", tags=["transferencias"])
async def rota_transferir(
    dados: TransferenciaRequest,
    request: Request,
    usuario: dict = Depends(usuario_autenticado),
    idempotency_key: str | None = Header(default=None, alias="Idempotency-Key"),
):
    return await transferencias.transferir(
        dados, _estado(request), usuario, idempotency_key
    )


# --- Sprint 3, Parte E: sincronizacao offline-first --------------------------


@router.post("/contas/{id_conta}/sincronizar", tags=["offline-first"])
async def rota_sincronizar(
    id_conta: int,
    dados: SincronizarRequest,
    request: Request,
    usuario: dict = Depends(usuario_autenticado),
    idempotency_key: str | None = Header(default=None, alias="Idempotency-Key"),
):
    return await contas_controller.sincronizar_operacao_pendente(
        id_conta, dados, _estado(request), usuario, idempotency_key
    )


# --- Sprint 3, Partes A e B: eleicao de lider (Bully) ------------------------
#
# Rotas entre agencias, sem JWT. Sprint 4: protegidas pelo token interno
# (cabecalho x-token-interno), exceto GET /bully/lider, que o app consulta.


@router.post("/bully/eleicao", tags=["bully"], dependencies=[Depends(autenticacao_interna)])
async def rota_eleicao(dados: MensagemEleicao, request: Request):
    await _estado(request).bully.receber_eleicao(dados.origemId, dados.vetorEnvio)
    return {"ok": True, "idAgencia": _estado(request).id_agencia}


@router.post(
    "/bully/coordenador", tags=["bully"], dependencies=[Depends(autenticacao_interna)]
)
async def rota_coordenador(dados: MensagemCoordenador, request: Request):
    await _estado(request).bully.receber_coordenador(dados.liderId, dados.vetorEnvio)
    return {"ok": True}


@router.get("/bully/lider", tags=["bully"])
async def rota_lider(request: Request):
    estado = _estado(request)
    return {"idAgencia": estado.id_agencia, "liderAtual": estado.bully.obter_lider_atual()}


# --- Sprint 4: Two-Phase Commit (rotas internas, com token) -----------------

_INTERNA = [Depends(autenticacao_interna)]


@router.post("/2pc/preparar", tags=["2pc"], dependencies=_INTERNA)
async def rota_preparar(dados: PrepararRequest, request: Request):
    return await protocolo_controller.preparar(dados, _estado(request))


@router.post("/2pc/decidir", tags=["2pc"], dependencies=_INTERNA)
async def rota_decidir(dados: DecidirRequest, request: Request):
    return await protocolo_controller.decidir(dados, _estado(request))


@router.post("/2pc/coordenar", tags=["2pc"], dependencies=_INTERNA)
async def rota_coordenar(dados: TransferenciaRequest, request: Request):
    return await transferencias.coordenar_a_requisicao(dados, _estado(request))


@router.get("/2pc/status/{tx_id}", tags=["2pc"], dependencies=_INTERNA)
async def rota_status_tx(tx_id: str, request: Request):
    return _estado(request).coordenador.status_de(tx_id)


@router.get("/2pc/transacoes", tags=["2pc"], dependencies=_INTERNA)
async def rota_transacoes(request: Request):
    return await protocolo_controller.transacoes(_estado(request))


# --- Rota utilitaria (publica) ---------------------------------------------


@router.get("/status", tags=["status"])
async def rota_status(request: Request):
    return await contas_controller.status_agencia(_estado(request))
