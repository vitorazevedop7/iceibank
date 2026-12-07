"""Sprint 4, Parte B - papel de PARTICIPANTE no Two-Phase Commit.

Cada agencia envolvida numa transferencia participa da transacao: a dona da conta
de origem com a operacao DEBITO, a dona da conta de destino com CREDITO. Se as duas
contas estao na mesma agencia, ela participa duas vezes da mesma transacao - por
isso a chave de cada participacao e "txId:tipo", e nao so o txId.

Regras:
- FASE 1 (preparar): so vota SIM se tem certeza de que conseguira aplicar a
  operacao. Ao votar SIM num debito, RESERVA o valor. A promessa e gravada em disco
  ANTES de a resposta sair.
- FASE 2 (decidir): aplica (COMMIT) ou descarta (ABORT). Saldo, reserva e estado da
  participacao mudam juntos, numa unica gravacao atomica.
- Tudo e idempotente: a rede pode repetir a pergunta ou a decisao.
- Quem votou SIM e nao recebeu a decisao esta EM DUVIDA: nao decide sozinho;
  pergunta ao coordenador, repetidamente, ate ter a resposta.

Concorrencia: um unico event loop. Os trechos que leem e alteram contas e
participacoes nao tem nenhum `await` no meio, entao duas transacoes simultaneas da
mesma conta nunca intercalam entre a checagem do saldo disponivel e a reserva.
"""

import asyncio

import httpx

from src import config
from src.auth.interna import cabecalhos_internos
from src.services.falhas import falhar
from src.services.saldo import saldo_disponivel

PREPARADO = "PREPARADO"
COMMITADO = "COMMITADO"
ABORTADO = "ABORTADO"


class Participante:
    def __init__(
        self,
        id_agencia: int,
        relogio,
        registro,
        persistencia,
        agencias: list[dict] | None = None,
        transporte: httpx.AsyncBaseTransport | None = None,
    ) -> None:
        self.id_agencia = id_agencia
        self.relogio = relogio
        self.registro = registro
        self.persistencia = persistencia
        self.agencias = agencias or config.AGENCIAS
        self._cliente = httpx.AsyncClient(
            timeout=config.TIMEOUT_2PC_MS / 1000,
            transport=transporte,
            headers=cabecalhos_internos(),
        )
        self._avisou_bloqueio: set[str] = set()
        self._resolvendo = False
        self._tarefa: asyncio.Task | None = None

    @property
    def contas(self):
        return self.persistencia.contas

    @property
    def participacoes(self) -> dict[str, dict]:
        return self.persistencia.participacoes

    def _url(self, id_agencia: int) -> str:
        return next(a["url"] for a in self.agencias if a["id"] == id_agencia)

    # --- FASE 1: votacao -------------------------------------------------------

    async def preparar(
        self, tx_id: str, operacao: dict, coordenador: int, vetor_envio: list[int] | None
    ) -> dict:
        if vetor_envio:
            await self.relogio.ao_receber(vetor_envio)

        chave = f"{tx_id}:{operacao['tipo']}"
        existente = self.participacoes.get(chave)
        if existente is not None:
            # Idempotencia: o coordenador pode repetir a pergunta. Responde o mesmo
            # voto, sem reservar de novo.
            voto = "NAO" if existente["estado"] == ABORTADO else "SIM"
            return {"voto": voto, "motivo": existente.get("motivo"), "repetida": True,
                    "vetorEnvio": await self.relogio.ao_enviar()}

        # ---- trecho sem await: checagem, reserva e gravacao ----
        conta = self.contas.get(operacao["idConta"])
        motivo = None
        if conta is None:
            motivo = f"Conta {operacao['idConta']} nao encontrada na Agencia {self.id_agencia}."
        elif operacao["tipo"] == "DEBITO" and saldo_disponivel(conta) < operacao["valor"]:
            motivo = (
                f"Saldo insuficiente na conta {conta.id}: disponivel {saldo_disponivel(conta)}, "
                f"solicitado {operacao['valor']}."
            )

        if motivo:
            self.participacoes[chave] = {
                "txId": tx_id, "coordenador": coordenador, "operacao": operacao,
                "estado": ABORTADO, "motivo": motivo,
            }
            self.persistencia.salvar()
            ts = await self.relogio.evento_local()
            self.registro.registrar("2PC_VOTO_NAO", ts, {"txId": tx_id, "motivo": motivo})
            return {"voto": "NAO", "motivo": motivo, "vetorEnvio": await self.relogio.ao_enviar()}

        if operacao["tipo"] == "DEBITO":
            conta.reservado += operacao["valor"]  # o dinheiro fica "travado"
        self.participacoes[chave] = {
            "txId": tx_id, "coordenador": coordenador, "operacao": operacao, "estado": PREPARADO,
        }
        self.persistencia.salvar()  # promessa duravel ANTES de responder SIM
        # ---- fim do trecho sem await ----

        ts = await self.relogio.evento_local()
        self.registro.registrar("2PC_VOTO_SIM", ts, {"txId": tx_id, "operacao": operacao})
        falhar("participante-apos-votar")  # caiu comprometido, antes de responder
        return {
            "voto": "SIM",
            "saldo": conta.saldo,
            "disponivel": saldo_disponivel(conta),
            "vetorEnvio": await self.relogio.ao_enviar(),
        }

    # --- FASE 2: decisao -------------------------------------------------------

    async def decidir(self, tx_id: str, decisao: str, vetor_envio: list[int] | None) -> dict:
        if vetor_envio:
            await self.relogio.ao_receber(vetor_envio)

        minhas = [p for p in self.participacoes.values() if p["txId"] == tx_id]
        if not minhas:
            if decisao == "ABORT":
                # Nunca soube da transacao (ex.: o preparar nem chegou). Abortar o
                # que nao existe e trivialmente seguro.
                return {"ok": True, "vetorEnvio": await self.relogio.ao_enviar()}
            return {"erro": "Transacao desconhecida por este participante."}

        falhar("participante-antes-de-aplicar")  # caiu com a decisao em maos

        # ---- trecho sem await: aplica tudo e grava uma unica vez ----
        aplicadas = []
        for p in minhas:
            if p["estado"] != PREPARADO:
                continue  # ja aplicada antes: idempotencia
            op = p["operacao"]
            conta = self.contas[op["idConta"]]
            if decisao == "COMMIT":
                if op["tipo"] == "DEBITO":
                    conta.saldo -= op["valor"]
                    conta.reservado -= op["valor"]
                else:
                    conta.saldo += op["valor"]
                p["estado"] = COMMITADO
            else:
                if op["tipo"] == "DEBITO":
                    conta.reservado -= op["valor"]
                p["estado"] = ABORTADO
            aplicadas.append(op)
        if aplicadas:
            self.persistencia.salvar()
        # ---- fim do trecho sem await ----

        for op in aplicadas:
            ts = await self.relogio.evento_local()
            self.registro.registrar(
                f"2PC_{decisao}_APLICADO", ts,
                {"txId": tx_id, "tipo": op["tipo"], "idConta": op["idConta"], "valor": op["valor"]},
            )
        contas = {}
        for p in minhas:
            conta = self.contas.get(p["operacao"]["idConta"])
            if conta is not None:
                contas[str(conta.id)] = conta.para_dict()
        return {"ok": True, "contas": contas, "vetorEnvio": await self.relogio.ao_enviar()}

    # --- Em duvida: so resta perguntar ao coordenador ---------------------------

    async def resolver_em_duvida(self) -> None:
        if self._resolvendo:
            return
        self._resolvendo = True
        try:
            pendentes = {
                p["txId"]: p["coordenador"]
                for p in list(self.participacoes.values())
                if p["estado"] == PREPARADO
            }
            for tx_id, coordenador in pendentes.items():
                try:
                    resposta = await self._cliente.get(f"{self._url(coordenador)}/2pc/status/{tx_id}")
                    resposta.raise_for_status()
                    decisao = resposta.json().get("decisao")
                except (httpx.HTTPError, ValueError):
                    if tx_id not in self._avisou_bloqueio:
                        self._avisou_bloqueio.add(tx_id)
                        ts = await self.relogio.evento_local()
                        self.registro.registrar(
                            "2PC_BLOQUEADA_AGUARDANDO_COORDENADOR", ts,
                            {"txId": tx_id, "coordenador": coordenador},
                        )
                    continue
                if decisao in ("COMMIT", "ABORT"):
                    ts = await self.relogio.evento_local()
                    self.registro.registrar(
                        "2PC_RESOLVIDA_POR_CONSULTA", ts, {"txId": tx_id, "decisao": decisao}
                    )
                    await self.decidir(tx_id, decisao, None)
                    self._avisou_bloqueio.discard(tx_id)
                # EM_ANDAMENTO: o coordenador ainda esta na fase 1; espera.
        finally:
            self._resolvendo = False

    async def _laco(self) -> None:
        while True:
            try:
                await self.resolver_em_duvida()
            except Exception as erro:  # o laco nunca pode morrer em silencio
                print(f"[2PC] erro ao resolver transacoes em duvida: {erro!r}", flush=True)
            await asyncio.sleep(config.INTERVALO_RESOLUCAO_MS / 1000)

    def iniciar_resolucao(self) -> None:
        self._tarefa = asyncio.create_task(self._laco())

    async def encerrar(self) -> None:
        if self._tarefa is not None:
            self._tarefa.cancel()
        await self._cliente.aclose()
