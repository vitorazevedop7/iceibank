"""Sprint 4, Parte A - protecao das rotas internas (Bully e 2PC).

Ate o Sprint 3, qualquer pessoa que descobrisse a URL de uma agencia podia chamar
/bully/eleicao. Agora existem rotas que movimentam dinheiro (/2pc/preparar,
/2pc/decidir), entao elas so aceitam chamadas que tragam, no cabecalho
x-token-interno, o segredo compartilhado entre as agencias (TOKEN_INTERNO).

GET /bully/lider continua publico: o app Flutter do Sprint 3 consulta essa rota
para exibir a lider, e fecha-la quebraria o app.
"""

import hmac

from fastapi import Header, HTTPException, status

from src import config

CABECALHO = "x-token-interno"


def cabecalhos_internos() -> dict[str, str]:
    """Cabecalhos que toda chamada de uma agencia para outra leva."""
    return {CABECALHO: config.TOKEN_INTERNO}


def autenticacao_interna(
    token: str | None = Header(default=None, alias=CABECALHO),
) -> None:
    # compare_digest: comparacao em tempo constante, para o tempo de resposta nao
    # vazar quantos caracteres do segredo o chamador acertou.
    if not token or not config.TOKEN_INTERNO or not hmac.compare_digest(
        token.encode("utf-8"), config.TOKEN_INTERNO.encode("utf-8")
    ):
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail={"erro": "Token interno ausente ou invalido."},
        )
