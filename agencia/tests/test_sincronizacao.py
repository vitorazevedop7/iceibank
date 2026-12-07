"""Sprint 3, Parte E - testes do endpoint de sincronizacao offline-first.

Usa o TestClient do FastAPI sem entrar no `lifespan` (sem `with`), entao nao
conecta ao RabbitMQ nem dispara o Bully: so as rotas HTTP sao exercitadas.

Executar com:  python -m pytest tests/ -v
"""

import httpx
import pytest
from fastapi.testclient import TestClient

from src import config

# Sprint 4: src.main recusa subir sem TOKEN_INTERNO; o RabbitMQ passou a ser opcional.
config.TOKEN_INTERNO = config.TOKEN_INTERNO or "token-dos-testes"
config.RABBITMQ_URL = None

from src.main import criar_app  # noqa: E402


class RegistroFalso:
    def __init__(self) -> None:
        self.tipos: list[str] = []

    def registrar(self, tipo, timestamp_vetorial, detalhes):
        self.tipos.append(tipo)


@pytest.fixture
def cliente(tmp_path):
    # Estado duravel numa pasta temporaria: cada teste comeca sem contas.
    config.DATA_DIR = str(tmp_path)
    app = criar_app(0)
    app.state.registro = RegistroFalso()  # nao suja os logs reais em data/
    cliente = TestClient(app)
    token = cliente.post("/auth/login", json={"usuario": "ana", "senha": "senha123"}).json()[
        "access_token"
    ]
    cliente.headers["Authorization"] = f"Bearer {token}"
    assert cliente.post("/contas", json={"id": 0, "nomeAluno": "Ana", "saldoInicial": 100}).status_code == 201
    assert cliente.post("/contas", json={"id": 3, "nomeAluno": "Ana", "saldoInicial": 0}).status_code == 201
    return cliente


def ler(cliente, id_conta=0):
    resposta = cliente.get(f"/contas/{id_conta}")
    assert resposta.status_code == 200
    return resposta.json()


def sincronizar(cliente, vetor, tipo="DEPOSITO", valor=10, chave=None, id_conta=0, **extra):
    cabecalhos = {"Idempotency-Key": chave} if chave else {}
    return cliente.post(
        f"/contas/{id_conta}/sincronizar",
        json={"tipo": tipo, "valor": valor, "vetorConhecido": vetor, **extra},
        headers=cabecalhos,
    )


def test_consulta_de_saldo_devolve_o_vetor_atual(cliente):
    conta = ler(cliente)
    assert conta["saldo"] == 100
    assert conta["vetorAtual"] == [2, 0, 0]  # duas contas criadas = 2 eventos locais


def test_vetor_igual_aplica_a_operacao(cliente):
    vetor = ler(cliente)["vetorAtual"]
    resposta = sincronizar(cliente, vetor, "DEPOSITO", 50)
    assert resposta.status_code == 200
    corpo = resposta.json()
    assert corpo["resultado"] == "APLICADA"
    assert corpo["conta"]["saldo"] == 150
    # O vetor devolvido e o do proprio evento e serve de base para a proxima operacao.
    assert corpo["vetorAtual"] == ler(cliente)["vetorAtual"]
    assert sincronizar(cliente, corpo["vetorAtual"], "SAQUE", 30).json()["conta"]["saldo"] == 120


def test_mudanca_enquanto_offline_gera_409_com_o_estado_atual(cliente):
    vetor_antigo = ler(cliente)["vetorAtual"]
    # Mudanca feita "por outro caminho" enquanto o app estava offline.
    assert cliente.post("/contas/0/depositar", json={"valor": 25}).status_code == 200

    resposta = sincronizar(cliente, vetor_antigo, "SAQUE", 10)
    assert resposta.status_code == 409
    detalhe = resposta.json()["detail"]
    assert detalhe["vetorConhecido"] == vetor_antigo
    assert detalhe["relacao"] == "ANTES"
    assert detalhe["contaAtual"]["saldo"] == 125
    assert ler(cliente)["saldo"] == 125  # nada foi aplicado

    # Nova tentativa com o vetor devolvido no conflito: aplica.
    nova = sincronizar(cliente, detalhe["vetorAtual"], "SAQUE", 10)
    assert nova.status_code == 200
    assert nova.json()["conta"]["saldo"] == 115


def test_operacao_em_outra_conta_da_mesma_agencia_tambem_conflita(cliente):
    """Simplificacao do roteiro: o vetor e por agencia, nao por conta."""
    vetor = ler(cliente, 0)["vetorAtual"]
    cliente.post("/contas/3/depositar", json={"valor": 1})
    assert sincronizar(cliente, vetor).status_code == 409


def test_reenvio_com_a_mesma_chave_nao_aplica_duas_vezes(cliente):
    vetor = ler(cliente)["vetorAtual"]
    primeira = sincronizar(cliente, vetor, "DEPOSITO", 40, chave="op-1")
    segunda = sincronizar(cliente, vetor, "DEPOSITO", 40, chave="op-1")
    assert primeira.status_code == 200
    assert segunda.status_code == 200
    assert segunda.json()["repetida"] is True
    assert ler(cliente)["saldo"] == 140


def test_saque_sem_saldo_e_recusado_sem_alterar_o_vetor(cliente):
    vetor = ler(cliente)["vetorAtual"]
    resposta = sincronizar(cliente, vetor, "SAQUE", 1000)
    assert resposta.status_code == 400
    assert ler(cliente)["vetorAtual"] == vetor


def test_transferencia_local_pendente(cliente):
    # Sprint 4: a transferencia passa pelo 2PC. A Agencia 0 e a lider (coordena) e a
    # unica participante; as chamadas HTTP do coordenador voltam para o proprio app.
    app = cliente.app
    app.state.bully.lider_atual = 0
    app.state.coordenador._cliente = httpx.AsyncClient(
        transport=httpx.ASGITransport(app=app),
        headers={"x-token-interno": config.TOKEN_INTERNO},
    )
    app.state.coordenador.agencias = [{"id": 0, "url": "http://agencia0"}]
    vetor = ler(cliente)["vetorAtual"]
    resposta = sincronizar(cliente, vetor, "TRANSFERENCIA", 30, idDestino=3)
    assert resposta.status_code == 200
    assert resposta.json()["conta"]["saldo"] == 70
    assert ler(cliente, 3)["saldo"] == 30


def test_vetor_com_tamanho_errado_e_rejeitado(cliente):
    assert sincronizar(cliente, [0, 0]).status_code == 422


def test_sincronizar_exige_ser_dono_da_conta(cliente):
    token_bruno = cliente.post(
        "/auth/login", json={"usuario": "bruno", "senha": "senha123"}
    ).json()["access_token"]
    resposta = cliente.post(
        "/contas/0/sincronizar",
        json={"tipo": "DEPOSITO", "valor": 1, "vetorConhecido": [2, 0, 0]},
        headers={"Authorization": f"Bearer {token_bruno}"},
    )
    assert resposta.status_code == 403
