"""Sprint 4, Parte C - papel de COORDENADOR no Two-Phase Commit.

No ICEIBank, quem coordena cada transferencia e a agencia que o Bully elegeu como
lider (Sprint 3). Os participantes sao a agencia da conta de origem (DEBITO) e a da
conta de destino (CREDITO).

Pontos criticos:
- A decisao so vale depois de gravada em disco: e o "ponto sem volta". Se o
  coordenador cair logo depois, ao voltar ele sabe qual foi a decisao e a entrega.
- COMMIT so se TODOS votaram SIM. Falta de resposta dentro do prazo conta como NAO.
- A decisao precisa chegar a todos: quem estiver fora do ar recebe depois, pela
  reentrega periodica, ate confirmar.
- Aborto presumido: transacao que estava na fase 1 quando o coordenador caiu nunca
  teve decisao; ao voltar, ele decide ABORT. E seguro porque ninguem pode ter
  recebido COMMIT de uma decisao que nao existiu.
- Participante em duvida que pergunta por uma transacao desconhecida recebe ABORT,
  pela mesma logica.
"""

import asyncio
import uuid
from datetime import datetime, timezone

import httpx

from src import config
from src.auth.interna import cabecalhos_internos
from src.services.falhas import falhar

PREPARANDO = "PREPARANDO"
DECIDIDA = "DECIDIDA"
CONCLUIDA = "CONCLUIDA"


def _agora() -> str:
    return datetime.now(timezone.utc).isoformat()


class Coordenador:
    def __init__(
        self,
        id_agencia: int,
        relogio,
        registro,
        persistencia,
        eventos_nuvem=None,
        agencias: list[dict] | None = None,
        transporte: httpx.AsyncBaseTransport | None = None,
    ) -> None:
        self.id_agencia = id_agencia
        self.relogio = relogio
        self.registro = registro
        self.persistencia = persistencia
        self.eventos_nuvem = eventos_nuvem
        self.agencias = agencias or config.AGENCIAS
        self._cliente = httpx.AsyncClient(
            timeout=config.TIMEOUT_2PC_MS / 1000,
            transport=transporte,
            headers=cabecalhos_internos(),
        )
        self._reentregando = False
        self._tarefa: asyncio.Task | None = None
        self._tarefa_outbox: asyncio.Task | None = None
        self._publicando: set[str] = set()
        self._tarefas_publicacao: set[asyncio.Task] = set()

    @property
    def coordenacoes(self) -> dict[str, dict]:
        return self.persistencia.coordenacoes

    def _url(self, id_agencia: int) -> str:
        return next(a["url"] for a in self.agencias if a["id"] == id_agencia)

    # --- Fase 1 -------------------------------------------------------------------

    async def _pedir_voto(self, tx_id: str, p: dict, extras: dict) -> None:
        try:
            vetor_envio = await self.relogio.ao_enviar()
            self.registro.registrar(
                "2PC_PREPARAR_ENVIADO", vetor_envio,
                {"txId": tx_id, "para": p["agencia"], "operacao": p["operacao"]},
            )
            resposta = await self._cliente.post(
                f"{self._url(p['agencia'])}/2pc/preparar",
                json={"txId": tx_id, "operacao": p["operacao"],
                      "coordenador": self.id_agencia, "vetorEnvio": vetor_envio},
            )
            resposta.raise_for_status()
            corpo = resposta.json()
            await self.relogio.ao_receber(corpo["vetorEnvio"])
            p["voto"] = corpo["voto"]
            p["motivo"] = corpo.get("motivo")
            if p["operacao"]["tipo"] == "DEBITO" and "saldo" in corpo:
                extras["saldoPreparo"] = corpo["saldo"]
        except (httpx.HTTPError, ValueError, KeyError):
            # Sem resposta valida dentro do prazo conta como voto NAO.
            p["voto"] = "NAO"
            p["motivo"] = f"Agencia {p['agencia']} nao respondeu a tempo."
            ts = await self.relogio.evento_local()
            self.registro.registrar("2PC_VOTO_TIMEOUT", ts, {"txId": tx_id, "agencia": p["agencia"]})

    # --- Fase 2 -------------------------------------------------------------------

    async def _entregar_decisao(self, coord: dict, p: dict, extras: dict | None = None) -> None:
        if p["confirmou"]:
            return
        try:
            vetor_envio = await self.relogio.ao_enviar()
            self.registro.registrar(
                "2PC_DECISAO_ENVIADA", vetor_envio,
                {"txId": coord["txId"], "para": p["agencia"], "decisao": coord["decisao"]},
            )
            resposta = await self._cliente.post(
                f"{self._url(p['agencia'])}/2pc/decidir",
                json={"txId": coord["txId"], "decisao": coord["decisao"], "vetorEnvio": vetor_envio},
            )
            resposta.raise_for_status()
            corpo = resposta.json()
            if corpo.get("vetorEnvio"):
                await self.relogio.ao_receber(corpo["vetorEnvio"])
            p["confirmou"] = True
            if extras is not None and p["operacao"]["tipo"] == "DEBITO":
                conta = corpo.get("contas", {}).get(str(p["operacao"]["idConta"]))
                if conta:
                    extras["saldoOrigem"] = conta["saldo"]
        except (httpx.HTTPError, ValueError):
            pass  # participante fora do ar: a reentrega periodica tenta de novo

    async def _concluir_se_tudo_confirmado(self, coord: dict) -> None:
        if coord["estado"] == DECIDIDA and all(p["confirmou"] for p in coord["participantes"]):
            coord["estado"] = CONCLUIDA
            self.persistencia.salvar()
            ts = await self.relogio.evento_local()
            self.registro.registrar(
                "2PC_CONCLUIDA", ts, {"txId": coord["txId"], "decisao": coord["decisao"]}
            )

    def _resumo(self, coord: dict, extras: dict) -> dict:
        saldo_origem = extras.get("saldoOrigem")
        if saldo_origem is None and "saldoPreparo" in extras:
            # O debito nao confirmou a tempo: estimativa a partir do saldo da fase 1.
            saldo_origem = extras["saldoPreparo"] - (coord["valor"] if coord["decisao"] == "COMMIT" else 0)
        return {
            "txId": coord["txId"],
            "resultado": coord["decisao"],
            "coordenador": self.id_agencia,
            "motivos": [p["motivo"] for p in coord["participantes"] if p["voto"] != "SIM"],
            "pendentesDeConfirmacao": [p["agencia"] for p in coord["participantes"] if not p["confirmou"]],
            "saldoOrigem": saldo_origem,
        }

    async def coordenar(self, id_origem: int, id_destino: int, valor: float) -> dict:
        tx_id = str(uuid.uuid4())

        def participante(id_conta: int, tipo: str) -> dict:
            return {
                "agencia": config.agencia_responsavel(id_conta),
                "operacao": {"tipo": tipo, "idConta": id_conta, "valor": valor},
                "voto": None, "motivo": None, "confirmou": False,
            }

        coord = {
            "txId": tx_id, "estado": PREPARANDO, "decisao": None,
            "idOrigem": id_origem, "idDestino": id_destino, "valor": valor,
            "iniciadaEm": _agora(), "decididaEm": None,
            "participantes": [participante(id_origem, "DEBITO"), participante(id_destino, "CREDITO")],
        }
        self.coordenacoes[tx_id] = coord
        self.persistencia.salvar()
        ts = await self.relogio.evento_local()
        self.registro.registrar(
            "2PC_INICIO", ts, {"txId": tx_id, "idOrigem": id_origem, "idDestino": id_destino, "valor": valor}
        )

        # FASE 1: pergunta a todos os participantes, em paralelo.
        extras: dict = {}
        await asyncio.gather(*(self._pedir_voto(tx_id, p, extras) for p in coord["participantes"]))
        falhar("coordenador-antes-de-decidir")

        # DECISAO: COMMIT so se TODOS votaram SIM. Gravar a decisao e o ponto sem volta.
        self._decidir(coord, "COMMIT" if all(p["voto"] == "SIM" for p in coord["participantes"]) else "ABORT")
        self.persistencia.salvar()
        ts = await self.relogio.evento_local()
        self.registro.registrar(f"2PC_DECISAO_{coord['decisao']}", ts, {"txId": tx_id})
        falhar("coordenador-apos-decidir")
        self._publicar_em_segundo_plano(coord)  # melhor esforco, fora do caminho critico

        # FASE 2: comunica a decisao a todos.
        await asyncio.gather(*(self._entregar_decisao(coord, p, extras) for p in coord["participantes"]))
        await self._concluir_se_tudo_confirmado(coord)
        return self._resumo(coord, extras)

    def _decidir(self, coord: dict, decisao: str) -> None:
        coord["decisao"] = decisao
        coord["estado"] = DECIDIDA
        coord["decididaEm"] = _agora()
        # Outbox (funcionalidade adicional): o evento do comprovante fica pendente
        # no MESMO arquivo e na MESMA gravacao que a decisao.
        coord["eventoPublicado"] = False

    # --- Outbox: evento do comprovante (funcionalidade adicional) -----------------
    #
    # Sem outbox, se a coordenadora caisse entre gravar a decisao e publicar no SNS
    # (ou se a nuvem estivesse fora do ar), o comprovante daquela transferencia
    # nunca seria gerado. Com outbox, "este evento ainda precisa ser publicado"
    # (eventoPublicado = False) e gravado JUNTO com a decisao, na mesma escrita
    # atomica. Um laco periodico publica o que estiver pendente e so marca como
    # publicado depois que o SNS confirma. Se cair depois de publicar e antes de
    # marcar, publica de novo: entrega "pelo menos uma vez", e a Lambda e
    # idempotente por txId.

    def _publicar_em_segundo_plano(self, coord: dict) -> None:
        if self.eventos_nuvem is None or not self.eventos_nuvem.ativo:
            return
        if coord["txId"] in self._publicando:
            return
        self._publicando.add(coord["txId"])
        tarefa = asyncio.create_task(self._publicar(coord))
        self._tarefas_publicacao.add(tarefa)
        tarefa.add_done_callback(self._tarefas_publicacao.discard)

    async def _publicar(self, coord: dict) -> None:
        try:
            if await self.eventos_nuvem.publicar(coord):
                coord["eventoPublicado"] = True
                self.persistencia.salvar()
        finally:
            self._publicando.discard(coord["txId"])

    def pendentes_de_publicacao(self) -> list[dict]:
        # Coordenacoes gravadas antes do outbox nao tem o campo: ficam de fora.
        return [
            c for c in self.coordenacoes.values()
            if c.get("decisao") and c.get("eventoPublicado", True) is False
        ]

    async def _laco_outbox(self) -> None:
        while True:
            await asyncio.sleep(config.INTERVALO_OUTBOX_MS / 1000)
            pendentes = [c for c in self.pendentes_de_publicacao() if c["txId"] not in self._publicando]
            for coord in pendentes:
                ts = await self.relogio.evento_local()
                self.registro.registrar("NUVEM_OUTBOX_REPUBLICANDO", ts, {"txId": coord["txId"]})
                self._publicar_em_segundo_plano(coord)

    # --- Reentrega e recuperacao ----------------------------------------------------

    async def reentregar_pendentes(self) -> None:
        if self._reentregando:
            return
        self._reentregando = True
        try:
            for coord in list(self.coordenacoes.values()):
                if coord["estado"] != DECIDIDA:
                    continue
                pendentes = [p for p in coord["participantes"] if not p["confirmou"]]
                await asyncio.gather(*(self._entregar_decisao(coord, p) for p in pendentes))
                await self._concluir_se_tudo_confirmado(coord)
        finally:
            self._reentregando = False

    def recuperar(self) -> list[str]:
        """Chamado UMA vez, ao subir, antes de aceitar requisicoes.

        Transacoes que estavam na fase 1 quando a agencia caiu nunca chegaram a uma
        decisao: sao abortadas ("aborto presumido"). As que ja tinham decisao
        gravada seguem para a reentrega normalmente.
        """
        abortadas = []
        for coord in self.coordenacoes.values():
            if coord["estado"] == PREPARANDO:
                self._decidir(coord, "ABORT")
                abortadas.append(coord["txId"])
        if abortadas:
            self.persistencia.salvar()
        return abortadas

    async def registrar_recuperacao(self, abortadas: list[str]) -> None:
        for tx_id in abortadas:
            ts = await self.relogio.evento_local()
            self.registro.registrar("2PC_ABORTO_PRESUMIDO", ts, {"txId": tx_id})

    def status_de(self, tx_id: str) -> dict:
        """Resposta a um participante em duvida: "qual foi a decisao?"."""
        coord = self.coordenacoes.get(tx_id)
        if coord is None:
            return {"txId": tx_id, "decisao": "ABORT",
                    "observacao": "transacao desconhecida (aborto presumido)"}
        if coord["decisao"]:
            return {"txId": tx_id, "decisao": coord["decisao"], "estado": coord["estado"]}
        return {"txId": tx_id, "decisao": "EM_ANDAMENTO", "estado": coord["estado"]}

    async def _laco(self) -> None:
        while True:
            await asyncio.sleep(config.INTERVALO_REENTREGA_MS / 1000)
            try:
                await self.reentregar_pendentes()
            except Exception as erro:
                print(f"[2PC] erro na reentrega: {erro!r}", flush=True)

    def iniciar_reentrega(self) -> None:
        self._tarefa = asyncio.create_task(self._laco())
        if self.eventos_nuvem is not None and self.eventos_nuvem.ativo:
            self._tarefa_outbox = asyncio.create_task(self._laco_outbox())

    async def encerrar(self) -> None:
        for tarefa in (self._tarefa, self._tarefa_outbox):
            if tarefa is not None:
                tarefa.cancel()
        await self._cliente.aclose()
