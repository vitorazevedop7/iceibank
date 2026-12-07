"""Parte A - configuracao da agencia e particionamento de contas entre as 3 agencias."""

import hashlib
import os
from pathlib import Path

from dotenv import load_dotenv

# Le agencia/.env, se existir (fora do Git: guarda a URL do RabbitMQ, que carrega
# usuario e senha). Variaveis ja definidas no terminal tem prioridade.
load_dotenv(Path(__file__).resolve().parent.parent / ".env")

# OFFSET pessoal (dois ultimos digitos da matricula), necessario apenas em maquina
# compartilhada de laboratorio. Pode ser sobrescrito por variavel de ambiente.
OFFSET = int(os.getenv("OFFSET", "0"))

NUMERO_AGENCIAS = 3
PORTA_BASE = int(os.getenv("PORTA_BASE", str(4000 + OFFSET)))

# Endereco que as agencias usam para chamar umas as outras (Bully e 2PC). E 127.0.0.1, e
# nao "localhost", de proposito: no Windows, "localhost" tenta primeiro o IPv6
# (::1), onde o uvicorn nao escuta, e cada conexao nova leva ~2 s para cair no
# IPv4 - mais que o timeout de 1 s do Bully, o que faria uma agencia viva parecer
# morta numa eleicao.
HOST_AGENCIAS = os.getenv("HOST_AGENCIAS", "127.0.0.1")

# Sprint 4: em containers, as agencias se enxergam pelo nome do servico do
# docker compose (agencia-0, agencia-1, agencia-2), nao por 127.0.0.1.
# AGENCIAS_HOSTS="agencia-0,agencia-1,agencia-2" define um host por agencia.
_HOSTS = os.getenv("AGENCIAS_HOSTS", ",".join([HOST_AGENCIAS] * NUMERO_AGENCIAS)).split(",")

# AGENCIA_URL_<id> sobrescreve a URL completa de uma agencia (util na nuvem, onde
# cada agencia tem uma URL publica propria).
AGENCIAS = [
    {
        "id": i,
        "url": os.getenv(f"AGENCIA_URL_{i}", f"http://{_HOSTS[i].strip()}:{PORTA_BASE + i}"),
    }
    for i in range(NUMERO_AGENCIAS)
]

# --- Sprint 4: estado duravel e rotas internas --------------------------------

# Onde ficam os arquivos que precisam sobreviver a um reinicio (estado e logs).
# Em containers aponta para o volume montado em /dados.
DATA_DIR = os.getenv("DATA_DIR", str(Path(__file__).resolve().parent.parent / "data"))

# Segredo compartilhado entre as agencias, enviado no cabecalho x-token-interno
# em todas as chamadas das rotas internas (Bully e 2PC).
TOKEN_INTERNO = os.getenv("TOKEN_INTERNO", "")

# Prazos do 2PC (funcionalidade adicional "timeouts configuraveis" de brinde):
# prazo do voto/decisao, intervalo de reentrega da decisao e de consulta de quem
# esta em duvida.
TIMEOUT_2PC_MS = int(os.getenv("TIMEOUT_2PC_MS", "2000"))
INTERVALO_REENTREGA_MS = int(os.getenv("INTERVALO_REENTREGA_MS", "3000"))
INTERVALO_RESOLUCAO_MS = int(os.getenv("INTERVALO_RESOLUCAO_MS", "3000"))
# Outbox (funcionalidade adicional): de quanto em quanto tempo a coordenadora tenta
# publicar de novo os eventos de comprovante que ainda nao chegaram ao SNS.
INTERVALO_OUTBOX_MS = int(os.getenv("INTERVALO_OUTBOX_MS", "5000"))


def agencia_responsavel(id_conta: int) -> int:
    """Retorna o id da agencia dona da conta.

    A particao e por resto da divisao: conta 0 -> Agencia 0, conta 1 -> Agencia 1,
    conta 2 -> Agencia 2, conta 3 -> Agencia 0, e assim por diante. Cada conta
    pertence a exatamente uma agencia (particao, nao replicacao).
    """
    return id_conta % NUMERO_AGENCIAS


def url_da_agencia(id_agencia: int) -> str:
    """Endereco HTTP da agencia informada."""
    return next(a["url"] for a in AGENCIAS if a["id"] == id_agencia)


# --- Parte F: autenticacao -------------------------------------------------

# A mesma chave secreta e compartilhada pelas 3 agencias. Isso e proposital: um
# token emitido pela Agencia 0 precisa ser aceito pelas Agencias 1 e 2, porque o
# frontend pode usar qualquer agencia como porta de entrada.
JWT_SEGREDO = os.getenv("JWT_SEGREDO", "iceibank-sprint1-segredo-de-desenvolvimento")
JWT_ALGORITMO = "HS256"

# Expiracao curta: o token nao pode ser eterno (requisito 2 da Parte F).
EXPIRACAO_TOKEN_MINUTOS = int(os.getenv("EXPIRACAO_TOKEN_MINUTOS", "15"))

# --- Sprint 2: mensageria ----------------------------------------------------

# URL AMQP do broker (CloudAMQP ou RabbitMQ local, ex.: amqp://localhost).
RABBITMQ_URL = os.getenv("RABBITMQ_URL")

# --- Sprint 3: eleicao de lider (Bully) --------------------------------------

# Tempo maximo de espera por uma resposta de outra agencia (eleicao, anuncio de
# coordenador e heartbeat). Passou desse tempo, a agencia e tratada como fora do ar.
BULLY_TIMEOUT_MS = int(os.getenv("BULLY_TIMEOUT_MS", "1000"))

# Intervalo entre duas verificacoes da lider (heartbeat).
BULLY_INTERVALO_MS = int(os.getenv("BULLY_INTERVALO_MS", "3000"))


def _hash(senha: str) -> str:
    return hashlib.sha256(senha.encode("utf-8")).hexdigest()


# Base de usuarios do banco. Cada usuario e dono de um conjunto de contas, o que
# permite verificar AUTORIZACAO (nao apenas autenticacao): um usuario logado nao
# consegue operar uma conta que nao e dele.
#
# Note que as contas de um mesmo usuario podem estar em agencias diferentes,
# ja que a particao e por id_conta % 3.
USUARIOS = {
    "ana": {"senha_hash": _hash("senha123"), "contas": [0, 3]},
    "bruno": {"senha_hash": _hash("senha123"), "contas": [1, 4]},
    "carla": {"senha_hash": _hash("senha123"), "contas": [2, 5]},
}


def credenciais_validas(usuario: str, senha: str) -> bool:
    registro = USUARIOS.get(usuario)
    if registro is None:
        return False
    return registro["senha_hash"] == _hash(senha)
