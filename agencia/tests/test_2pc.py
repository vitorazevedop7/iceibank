"""Sprint 4 - testes do Two-Phase Commit com as 3 agencias simuladas em memoria.

Como em test_bully.py, a "rede" e um httpx.MockTransport que entrega cada
requisicao direto ao servico da agencia de destino, ou falha com ConnectError se
ela estiver "fora do ar". O estado duravel de cada agencia vai para uma pasta
temporaria do pytest.

Invariante verificado em todos os cenarios: a soma dos saldos nunca muda e, depois
que tudo se acalma, nenhuma reserva fica presa.
"""

import asyncio
import json

import httpx

from src.models.conta import Conta
from src.services.armazenamento import EstadoDuravel
from src.services.coordenador import Coordenador
from src.services.participante import Participante
from src.services.relogio_vetorial import RelogioVetorial

AGENCIAS = [{"id": i, "url": f"http://agencia{i}"} for i in range(3)]


class RegistroFalso:
    def __init__(self) -> None:
        self.tipos: list[str] = []

    def registrar(self, tipo, timestamp_vetorial, detalhes):
        self.tipos.append(tipo)


class Agencia:
    def __init__(self, id_agencia: int, pasta, transporte) -> None:
        self.id = id_agencia
        self.pasta = pasta
        self.transporte = transporte
        self.montar()

    def montar(self) -> None:
        """(Re)cria os servicos a partir do disco - e o que acontece num reinicio."""
        self.persistencia = EstadoDuravel(self.id, str(self.pasta))
        self.relogio = RelogioVetorial(self.id, 3)
        self.registro = RegistroFalso()
        self.participante = Participante(
            self.id, self.relogio, self.registro, self.persistencia, AGENCIAS, self.transporte
        )
        self.coordenador = Coordenador(
            self.id, self.relogio, self.registro, self.persistencia,
            agencias=AGENCIAS, transporte=self.transporte,
        )


class Rede:
    def __init__(self, tmp_path) -> None:
        self.vivas: set[int] = {0, 1, 2}
        self.transporte = httpx.MockTransport(self._entregar)
        self.agencias = {i: Agencia(i, tmp_path / f"ag{i}", self.transporte) for i in range(3)}
        for i, saldo in [(0, 1000.0), (1, 500.0), (2, 300.0)]:
            ag = self.agencias[i]
            ag.persistencia.contas[i] = Conta(id=i, nome_aluno=f"c{i}", saldo=saldo)
            ag.persistencia.salvar()

    async def _entregar(self, request: httpx.Request) -> httpx.Response:
        destino = int(request.url.host.removeprefix("agencia"))
        if destino not in self.vivas:
            raise httpx.ConnectError("agencia fora do ar", request=request)
        ag = self.agencias[destino]
        caminho = request.url.path
        if caminho == "/2pc/preparar":
            c = json.loads(request.content)
            r = await ag.participante.preparar(c["txId"], c["operacao"], c["coordenador"], c["vetorEnvio"])
        elif caminho == "/2pc/decidir":
            c = json.loads(request.content)
            r = await ag.participante.decidir(c["txId"], c["decisao"], c["vetorEnvio"])
            if "erro" in r:
                return httpx.Response(409, json=r)
        elif caminho.startswith("/2pc/status/"):
            r = ag.coordenador.status_de(caminho.rsplit("/", 1)[1])
        else:
            return httpx.Response(404)
        return httpx.Response(200, json=r)

    def conta(self, id_conta: int) -> Conta:
        return self.agencias[id_conta % 3].persistencia.contas[id_conta]

    def soma(self) -> float:
        return sum(self.conta(i).saldo for i in range(3))

    def reservado(self) -> float:
        return sum(self.conta(i).reservado for i in range(3))


def test_commit_debita_e_credita(tmp_path):
    rede = Rede(tmp_path)
    r = asyncio.run(rede.agencias[2].coordenador.coordenar(0, 1, 100))
    assert r["resultado"] == "COMMIT"
    assert r["saldoOrigem"] == 900
    assert rede.conta(0).saldo == 900 and rede.conta(1).saldo == 600
    assert rede.soma() == 1800 and rede.reservado() == 0


def test_saldo_insuficiente_aborta_sem_efeito(tmp_path):
    rede = Rede(tmp_path)
    r = asyncio.run(rede.agencias[2].coordenador.coordenar(0, 1, 5000))
    assert r["resultado"] == "ABORT"
    assert "Saldo insuficiente" in r["motivos"][0]
    assert rede.conta(0).saldo == 1000 and rede.conta(1).saldo == 500
    assert rede.reservado() == 0


def test_conta_inexistente_aborta_e_nao_debita(tmp_path):
    """O caso em que, no Sprint 2, o dinheiro sumia."""
    rede = Rede(tmp_path)
    r = asyncio.run(rede.agencias[2].coordenador.coordenar(0, 99, 10))
    assert r["resultado"] == "ABORT"
    assert rede.conta(0).saldo == 1000 and rede.reservado() == 0


def test_mesma_agencia_participa_duas_vezes(tmp_path):
    rede = Rede(tmp_path)
    ag0 = rede.agencias[0].persistencia
    ag0.contas[3] = Conta(id=3, nome_aluno="c3", saldo=0)
    r = asyncio.run(rede.agencias[2].coordenador.coordenar(0, 3, 40))
    assert r["resultado"] == "COMMIT"
    assert ag0.contas[0].saldo == 960 and ag0.contas[3].saldo == 40
    assert len([k for k in ag0.participacoes if k.endswith(":DEBITO") or k.endswith(":CREDITO")]) == 2


def test_participante_fora_do_ar_e_voto_nao(tmp_path):
    rede = Rede(tmp_path)
    rede.vivas.discard(1)
    r = asyncio.run(rede.agencias[2].coordenador.coordenar(0, 1, 100))
    assert r["resultado"] == "ABORT"
    assert r["pendentesDeConfirmacao"] == [1]  # o ABORT sera reentregue quando ela voltar
    assert rede.conta(0).saldo == 1000 and rede.reservado() == 0


def test_decisao_repetida_e_idempotente(tmp_path):
    rede = Rede(tmp_path)

    async def cenario():
        p = rede.agencias[0].participante
        assert (await p.preparar("t1", {"tipo": "DEBITO", "idConta": 0, "valor": 100}, 2, None))["voto"] == "SIM"
        assert (await p.preparar("t1", {"tipo": "DEBITO", "idConta": 0, "valor": 100}, 2, None))["voto"] == "SIM"
        assert rede.conta(0).reservado == 100  # a pergunta repetida nao reservou de novo
        await p.decidir("t1", "COMMIT", None)
        await p.decidir("t1", "COMMIT", None)

    asyncio.run(cenario())
    assert rede.conta(0).saldo == 900 and rede.conta(0).reservado == 0


def test_reserva_impede_gastar_o_mesmo_saldo_duas_vezes(tmp_path):
    rede = Rede(tmp_path)

    async def cenario():
        p = rede.agencias[0].participante
        op = {"tipo": "DEBITO", "idConta": 0, "valor": 700}
        return [(await p.preparar(t, op, 2, None))["voto"] for t in ("a", "b")]

    assert asyncio.run(cenario()) == ["SIM", "NAO"]


def test_aborto_presumido_e_resolucao_por_consulta(tmp_path):
    """Coordenador caiu depois da fase 1, antes de decidir (cenario 3 da Parte D)."""
    rede = Rede(tmp_path)

    async def cenario():
        coord = rede.agencias[2]
        # Simula a fase 1 completa sem decisao: grava a coordenacao e prepara os dois.
        coord.persistencia.coordenacoes["tx"] = {
            "txId": "tx", "estado": "PREPARANDO", "decisao": None,
            "idOrigem": 0, "idDestino": 1, "valor": 100, "participantes": [
                {"agencia": 0, "operacao": {"tipo": "DEBITO", "idConta": 0, "valor": 100},
                 "voto": "SIM", "motivo": None, "confirmou": False},
                {"agencia": 1, "operacao": {"tipo": "CREDITO", "idConta": 1, "valor": 100},
                 "voto": "SIM", "motivo": None, "confirmou": False},
            ],
        }
        coord.persistencia.salvar()
        await rede.agencias[0].participante.preparar("tx", {"tipo": "DEBITO", "idConta": 0, "valor": 100}, 2, None)
        await rede.agencias[1].participante.preparar("tx", {"tipo": "CREDITO", "idConta": 1, "valor": 100}, 2, None)

        # Coordenador fora do ar: os participantes ficam bloqueados, com a reserva.
        rede.vivas.discard(2)
        await rede.agencias[0].participante.resolver_em_duvida()
        assert "2PC_BLOQUEADA_AGUARDANDO_COORDENADOR" in rede.agencias[0].registro.tipos
        assert rede.conta(0).reservado == 100

        # Coordenador volta: reinicia a partir do disco e presume ABORT.
        coord.montar()
        rede.vivas.add(2)
        assert coord.coordenador.recuperar() == ["tx"]
        await rede.agencias[0].participante.resolver_em_duvida()
        await coord.coordenador.reentregar_pendentes()

    asyncio.run(cenario())
    assert rede.agencias[2].persistencia.coordenacoes["tx"]["estado"] == "CONCLUIDA"
    assert rede.conta(0).saldo == 1000 and rede.conta(1).saldo == 500
    assert rede.reservado() == 0


def test_estado_sobrevive_ao_reinicio(tmp_path):
    rede = Rede(tmp_path)
    asyncio.run(rede.agencias[2].coordenador.coordenar(0, 1, 100))
    rede.agencias[0].montar()  # "reinicia" a agencia 0 lendo so o disco
    assert rede.conta(0).saldo == 900
    assert not list(tmp_path.glob("ag0/*.tmp"))  # nenhum temporario esquecido


class NuvemFalsa:
    """Substitui EventosNuvem: comeca fora do ar e pode "voltar"."""

    def __init__(self) -> None:
        self.ativo = True
        self.no_ar = False
        self.publicados: list[str] = []

    async def publicar(self, coord, via_outbox=False) -> bool:
        if not self.no_ar:
            return False
        self.publicados.append(coord["txId"])
        return True


def test_outbox_publica_o_que_ficou_pendente(tmp_path):
    """Funcionalidade adicional: a nuvem estava fora na hora da decisao."""
    rede = Rede(tmp_path)
    nuvem = NuvemFalsa()
    coord = rede.agencias[2].coordenador
    coord.eventos_nuvem = nuvem

    async def cenario():
        r = await coord.coordenar(0, 1, 100)
        await asyncio.sleep(0)  # deixa a tentativa em segundo plano rodar (e falhar)
        await asyncio.sleep(0)
        assert [c["txId"] for c in coord.pendentes_de_publicacao()] == [r["txId"]]

        # A coordenadora "reinicia": o pendente continua no disco.
        rede.agencias[2].montar()
        novo = rede.agencias[2].coordenador
        novo.eventos_nuvem = nuvem
        assert [c["txId"] for c in novo.pendentes_de_publicacao()] == [r["txId"]]

        nuvem.no_ar = True
        for c in novo.pendentes_de_publicacao():
            await novo._publicar(c)
        assert novo.pendentes_de_publicacao() == []
        return r["txId"]

    tx_id = asyncio.run(cenario())
    assert nuvem.publicados == [tx_id]
