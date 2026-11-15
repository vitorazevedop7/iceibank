"""Sprint 3 - testes do algoritmo de Bully com as 3 agencias simuladas em memoria.

A "rede" e um httpx.MockTransport: cada requisicao e entregue direto ao servico da
agencia de destino, ou falha com ConnectError se ela estiver "fora do ar".

Executar com:  python -m pytest tests/ -v
"""

import asyncio
import json

import httpx

from src.services.bully import ServicoBully
from src.services.relogio_vetorial import RelogioVetorial

AGENCIAS = [{"id": i, "url": f"http://agencia{i}"} for i in range(3)]


class RegistroFalso:
    """Substitui o RegistroEventos para nao escrever nos logs reais em data/."""

    def __init__(self) -> None:
        self.eventos: list[tuple[str, list[int], dict]] = []

    def registrar(self, tipo: str, timestamp_vetorial: list[int], detalhes: dict) -> None:
        self.eventos.append((tipo, list(timestamp_vetorial), detalhes))

    def tipos(self) -> list[str]:
        return [tipo for tipo, _, _ in self.eventos]


class Rede:
    def __init__(self) -> None:
        self.vivas: set[int] = set()
        self.servicos: dict[int, ServicoBully] = {}
        self.transporte = httpx.MockTransport(self._entregar)

    def subir(self, id_agencia: int) -> ServicoBully:
        servico = ServicoBully(
            id_agencia,
            AGENCIAS,
            RelogioVetorial(id_agencia, 3),
            RegistroFalso(),
            transporte=self.transporte,
        )
        self.servicos[id_agencia] = servico
        self.vivas.add(id_agencia)
        return servico

    def derrubar(self, id_agencia: int) -> None:
        self.vivas.discard(id_agencia)

    async def _entregar(self, request: httpx.Request) -> httpx.Response:
        destino = int(request.url.host.removeprefix("agencia"))
        if destino not in self.vivas:
            raise httpx.ConnectError("agencia fora do ar", request=request)
        servico = self.servicos[destino]
        if request.url.path == "/bully/eleicao":
            corpo = json.loads(request.content)
            await servico.receber_eleicao(corpo["origemId"], corpo["vetorEnvio"])
        elif request.url.path == "/bully/coordenador":
            corpo = json.loads(request.content)
            await servico.receber_coordenador(corpo["liderId"], corpo["vetorEnvio"])
        elif request.url.path == "/bully/lider":
            return httpx.Response(
                200, json={"idAgencia": destino, "liderAtual": servico.lider_atual}
            )
        return httpx.Response(200, json={"ok": True})

    def lideres(self) -> dict[int, int | None]:
        return {i: self.servicos[i].lider_atual for i in sorted(self.vivas)}


async def assentar() -> None:
    """Deixa as eleicoes disparadas em segundo plano terminarem."""
    for _ in range(50):
        await asyncio.sleep(0.01)


def test_tempestade_inicial_converge_para_o_maior_id():
    async def cenario():
        rede = Rede()
        servicos = [rede.subir(i) for i in range(3)]
        # As tres iniciam eleicao ao mesmo tempo, como na subida real.
        await asyncio.gather(*(s.iniciar_eleicao() for s in servicos))
        await assentar()
        return rede.lideres()

    assert asyncio.run(cenario()) == {0: 2, 1: 2, 2: 2}


def test_agencia_menor_sozinha_se_elege():
    async def cenario():
        rede = Rede()
        a0 = rede.subir(0)
        await a0.iniciar_eleicao()
        await assentar()
        return a0.lider_atual, a0.registro.tipos()

    lider, tipos = asyncio.run(cenario())
    assert lider == 0
    assert tipos[0] == "ELEICAO_INICIADA"
    assert "TORNOU_LIDER" in tipos


def test_maior_que_sobe_depois_contesta_a_lideranca():
    """A 2 sobe depois que a 0 ja se elegeu: ao subir ela inicia a propria eleicao e vence."""

    async def cenario():
        rede = Rede()
        a0 = rede.subir(0)
        await a0.iniciar_eleicao()
        await assentar()
        antes = a0.lider_atual
        a2 = rede.subir(2)
        await a2.iniciar_eleicao()
        await assentar()
        return antes, rede.lideres()

    antes, depois = asyncio.run(cenario())
    assert antes == 0
    assert depois == {0: 2, 2: 2}


def test_anuncio_de_lider_menor_e_contestado():
    """Se a 2 recebe COORDENADOR da 0 (corrida na subida), ela retoma a lideranca."""

    async def cenario():
        rede = Rede()
        for i in range(3):
            rede.subir(i)
        await rede.servicos[2].receber_coordenador(0, [1, 0, 0])
        await assentar()
        return rede.lideres()

    assert asyncio.run(cenario()) == {0: 2, 1: 2, 2: 2}


def test_heartbeat_detecta_queda_da_lider_e_reelege():
    async def cenario():
        rede = Rede()
        servicos = [rede.subir(i) for i in range(3)]
        await asyncio.gather(*(s.iniciar_eleicao() for s in servicos))
        await assentar()

        rede.derrubar(2)
        await asyncio.gather(servicos[0].verificar_lider(), servicos[1].verificar_lider())
        await assentar()
        return rede.lideres(), servicos[0].registro.tipos()

    lideres, tipos_a0 = asyncio.run(cenario())
    assert lideres == {0: 1, 1: 1}
    assert "LIDER_NAO_RESPONDEU" in tipos_a0


def test_heartbeat_com_lider_viva_nao_dispara_eleicao():
    async def cenario():
        rede = Rede()
        servicos = [rede.subir(i) for i in range(3)]
        await asyncio.gather(*(s.iniciar_eleicao() for s in servicos))
        await assentar()
        quantidade_antes = len(servicos[0].registro.eventos)
        await servicos[0].verificar_lider()
        return len(servicos[0].registro.eventos) - quantidade_antes

    assert asyncio.run(cenario()) == 0


def test_mensagens_de_eleicao_carregam_o_relogio_vetorial():
    async def cenario():
        rede = Rede()
        a1 = rede.subir(1)
        a2 = rede.subir(2)
        await a1.iniciar_eleicao()
        await assentar()
        return a2.registro.eventos

    eventos_a2 = asyncio.run(cenario())
    recebida = next(e for e in eventos_a2 if e[0] == "ELEICAO_RECEBIDA")
    # A 2 recebeu um vetor da 1 (posicao 1 > 0) e incrementou a propria posicao.
    _, vetor, detalhes = recebida
    assert vetor[1] >= 1 and vetor[2] >= 1
    assert detalhes == {"de": 1, "minhaId": 2}
