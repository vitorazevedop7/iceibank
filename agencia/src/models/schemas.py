"""Schemas Pydantic: validacao de entrada e formato de saida da API."""

from typing import Literal

from pydantic import BaseModel, Field

from src import config


class CriarContaRequest(BaseModel):
    id: int = Field(ge=0, description="Identificador da conta; define a agencia dona (id % 3)")
    nomeAluno: str = Field(min_length=1)
    saldoInicial: float = Field(default=0.0, ge=0)


class ValorRequest(BaseModel):
    valor: float = Field(gt=0, description="Valor da operacao; precisa ser positivo")


class TransferenciaRequest(BaseModel):
    idOrigem: int = Field(ge=0)
    idDestino: int = Field(ge=0)
    valor: float = Field(gt=0)


class MensagemCredito(BaseModel):
    """Mensagem publicada no RabbitMQ para creditar uma conta de outra agencia.

    Validada ao ser consumida: a mensagem vem de fora do processo, entao nao e
    confiavel so por ter chegado na fila.
    """

    idMensagem: str = Field(min_length=1)
    idOrigem: int = Field(ge=0)
    idConta: int = Field(ge=0)
    valor: float = Field(gt=0)
    vetorEnvio: list[int] = Field(
        min_length=config.NUMERO_AGENCIAS,
        max_length=config.NUMERO_AGENCIAS,
        description="Vetor do relogio da agencia de origem no momento do envio",
    )
    origemAgencia: int = Field(ge=0, lt=config.NUMERO_AGENCIAS)


class LoginRequest(BaseModel):
    usuario: str
    senha: str


class TokenResponse(BaseModel):
    access_token: str
    token_type: str = "bearer"
    expira_em_segundos: int


class ContaResponse(BaseModel):
    id: int
    nomeAluno: str
    saldo: float


# --- Sprint 3: Bully ---------------------------------------------------------

_VETOR = dict(
    min_length=config.NUMERO_AGENCIAS,
    max_length=config.NUMERO_AGENCIAS,
)


class MensagemEleicao(BaseModel):
    origemId: int = Field(ge=0, lt=config.NUMERO_AGENCIAS)
    vetorEnvio: list[int] = Field(**_VETOR)


class MensagemCoordenador(BaseModel):
    liderId: int = Field(ge=0, lt=config.NUMERO_AGENCIAS)
    vetorEnvio: list[int] = Field(**_VETOR)


# --- Sprint 3: sincronizacao offline-first -----------------------------------


class SincronizarRequest(BaseModel):
    """Operacao feita pelo app enquanto estava offline.

    `vetorConhecido` e o vetor da agencia que o app tinha na ultima leitura da conta
    (devolvido por GET /contas/{id} em `vetorAtual`).
    """

    tipo: Literal["DEPOSITO", "SAQUE", "TRANSFERENCIA"]
    valor: float = Field(gt=0)
    vetorConhecido: list[int] = Field(**_VETOR)
    idDestino: int | None = Field(default=None, ge=0, description="Obrigatorio em TRANSFERENCIA")


# --- Sprint 4: Two-Phase Commit -----------------------------------------------


class OperacaoTx(BaseModel):
    """O que um participante faz numa transacao: debitar ou creditar uma conta sua."""

    tipo: Literal["DEBITO", "CREDITO"]
    idConta: int = Field(ge=0)
    valor: float = Field(gt=0)


class PrepararRequest(BaseModel):
    txId: str = Field(min_length=1)
    operacao: OperacaoTx
    coordenador: int = Field(ge=0, lt=config.NUMERO_AGENCIAS)
    vetorEnvio: list[int] | None = Field(default=None, **_VETOR)


class DecidirRequest(BaseModel):
    txId: str = Field(min_length=1)
    decisao: Literal["COMMIT", "ABORT"]
    vetorEnvio: list[int] | None = Field(default=None, **_VETOR)
