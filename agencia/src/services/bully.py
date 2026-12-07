"""Sprint 3 - eleicao de lider entre as agencias com o algoritmo de Bully.

Garcia-Molina (1982): vence sempre a agencia de MAIOR id entre as que estao no ar.

Parte A - mensagens de eleicao e de coordenador:

1. Quem inicia uma eleicao envia ELEICAO para todas as agencias de id maior.
2. Se nenhuma responder dentro do timeout, ela vence: vira lider e envia
   COORDENADOR para todas as outras.
3. Se alguma maior responder, essa maior conduz a propria eleicao; quem perguntou
   so espera o anuncio (e, se ele nao vier, o heartbeat dispara outra eleicao).
4. Quem recebe ELEICAO de um id menor responde 200 (o "OK" do algoritmo) e inicia a
   propria eleicao, porque tambem e candidata.

Parte B - heartbeat: de tempos em tempos a agencia consulta a lider que conhece.
Se ela nao responder, a agencia esquece a lider e inicia uma nova eleicao.

Concorrencia: diferente da sugestao do roteiro para Python (requests + threading),
este servico usa httpx assincrono e roda no MESMO event loop do uvicorn e do
consumidor do RabbitMQ. `lider_atual` so e lido e escrito por corrotinas desse loop,
sem ponto de suspensao no meio de uma leitura-e-escrita, entao nao precisa de lock -
o mesmo modelo de concorrencia adotado desde o Sprint 1.

Cada passo da eleicao e um evento do relogio vetorial e fica registrado no log da
agencia (data/eventos-agencia-X.jsonl), que e a materia-prima do
historico_lideranca.py.
"""

import asyncio

import httpx

from src.auth.interna import cabecalhos_internos
from src.services.registro_eventos import RegistroEventos
from src.services.relogio_vetorial import RelogioVetorial


class ServicoBully:
    def __init__(
        self,
        id_agencia: int,
        agencias: list[dict],
        relogio: RelogioVetorial,
        registro: RegistroEventos,
        timeout_ms: int = 1000,
        intervalo_heartbeat_ms: int = 3000,
        transporte: httpx.AsyncBaseTransport | None = None,
    ) -> None:
        self.id_agencia = id_agencia
        self.agencias = agencias
        self.relogio = relogio
        self.registro = registro
        self.timeout_s = timeout_ms / 1000
        self.intervalo_s = intervalo_heartbeat_ms / 1000

        self.lider_atual: int | None = None
        self.eleicao_em_andamento = False

        # `transporte` so e usado nos testes, para simular a rede entre as agencias.
        # Sprint 4: as rotas do Bully sao internas; toda chamada leva o token
        # compartilhado no cabecalho x-token-interno.
        self._cliente = httpx.AsyncClient(
            timeout=self.timeout_s, transport=transporte, headers=cabecalhos_internos()
        )
        self._tarefa_heartbeat: asyncio.Task | None = None
        # Referencias fortes para as eleicoes disparadas em segundo plano: o asyncio
        # guarda so referencias fracas para tarefas, e uma tarefa sem dono pode ser
        # coletada no meio da execucao.
        self._tarefas: set[asyncio.Task] = set()

    # --- utilitarios ---------------------------------------------------------

    def _agencias_com_id_maior(self) -> list[dict]:
        return [a for a in self.agencias if a["id"] > self.id_agencia]

    def _outras_agencias(self) -> list[dict]:
        return [a for a in self.agencias if a["id"] != self.id_agencia]

    def _url(self, id_agencia: int) -> str:
        return next(a["url"] for a in self.agencias if a["id"] == id_agencia)

    def _em_segundo_plano(self, corrotina) -> None:
        tarefa = asyncio.create_task(corrotina)
        self._tarefas.add(tarefa)
        tarefa.add_done_callback(self._tarefas.discard)

    async def _enviar(self, agencia: dict, caminho: str, corpo: dict) -> bool:
        """POST para outra agencia. True se ela respondeu 2xx dentro do timeout."""
        try:
            resposta = await self._cliente.post(f"{agencia['url']}{caminho}", json=corpo)
            return resposta.is_success
        except httpx.HTTPError:
            # Conexao recusada, timeout ou queda no meio: para o Bully, tudo isso
            # significa "nao respondeu".
            return False

    # --- Parte A: eleicao e coordenador -----------------------------------------

    async def iniciar_eleicao(self) -> None:
        if self.eleicao_em_andamento:
            return
        self.eleicao_em_andamento = True
        try:
            ts = await self.relogio.evento_local()
            self.registro.registrar("ELEICAO_INICIADA", ts, {"idAgencia": self.id_agencia})

            maiores = self._agencias_com_id_maior()

            async def perguntar(agencia: dict) -> bool:
                vetor_envio = await self.relogio.ao_enviar()
                return await self._enviar(
                    agencia,
                    "/bully/eleicao",
                    {"origemId": self.id_agencia, "vetorEnvio": vetor_envio},
                )

            # As maiores sao consultadas em paralelo: a eleicao demora no maximo um
            # timeout, e nao um timeout por agencia fora do ar.
            respostas = await asyncio.gather(*(perguntar(a) for a in maiores))
            alguem_respondeu = any(respostas)
        finally:
            self.eleicao_em_andamento = False

        if not alguem_respondeu:
            await self._tornar_me_lider()
        # Se alguma maior respondeu, e ela quem conduz a eleicao e anuncia o
        # resultado via /bully/coordenador.

    async def _tornar_me_lider(self) -> None:
        self.lider_atual = self.id_agencia
        ts = await self.relogio.evento_local()
        self.registro.registrar("TORNOU_LIDER", ts, {"idAgencia": self.id_agencia})

        async def anunciar(agencia: dict) -> None:
            vetor_envio = await self.relogio.ao_enviar()
            # Agencia fora do ar: descobre a lider quando voltar (ela inicia a
            # propria eleicao ao subir).
            await self._enviar(
                agencia,
                "/bully/coordenador",
                {"liderId": self.id_agencia, "vetorEnvio": vetor_envio},
            )

        await asyncio.gather(*(anunciar(a) for a in self._outras_agencias()))

    async def receber_eleicao(self, origem_id: int, vetor_recebido: list[int]) -> None:
        ts = await self.relogio.ao_receber(vetor_recebido)
        self.registro.registrar(
            "ELEICAO_RECEBIDA", ts, {"de": origem_id, "minhaId": self.id_agencia}
        )
        # O 200 da rota ja e o "OK" do algoritmo. A eleicao propria roda em segundo
        # plano para a resposta sair na hora: se a rota esperasse a eleicao inteira,
        # quem perguntou poderia estourar o timeout e se declarar lider por engano.
        self._em_segundo_plano(self.iniciar_eleicao())

    async def receber_coordenador(self, lider_id: int, vetor_recebido: list[int]) -> None:
        ts = await self.relogio.ao_receber(vetor_recebido)
        if lider_id < self.id_agencia:
            # Uma agencia de id MENOR se declarou lider enquanto esta estava no ar
            # (corrida na subida: ela perguntou antes de esta estar ouvindo). Pela
            # regra do Bully esse anuncio NAO VALE: esta agencia nao o aceita e
            # contesta com uma eleicao propria. Sprint 4: antes ela aceitava o
            # anuncio e so depois contestava, e por um instante ficava com a lider
            # errada - o que agora importa, porque a lider coordena o 2PC.
            self.registro.registrar(
                "LIDER_MENOR_REJEITADO", ts, {"liderId": lider_id, "agencia": self.id_agencia}
            )
            self._em_segundo_plano(self.iniciar_eleicao())
            return
        self.lider_atual = lider_id
        self.registro.registrar(
            "LIDER_ANUNCIADO", ts, {"liderId": lider_id, "agencia": self.id_agencia}
        )

    def obter_lider_atual(self) -> int | None:
        return self.lider_atual

    # --- Parte B: heartbeat ---------------------------------------------------------

    async def verificar_lider(self) -> None:
        if self.lider_atual is None:
            await self.iniciar_eleicao()
            return
        if self.lider_atual == self.id_agencia:
            return  # eu sou a lider, nada a verificar

        lider = self.lider_atual
        try:
            resposta = await self._cliente.get(f"{self._url(lider)}/bully/lider")
            resposta.raise_for_status()
        except httpx.HTTPError:
            # Pode ter chegado um anuncio de outra lider enquanto esperavamos a
            # resposta; so derruba a lider se ela ainda for a mesma.
            if self.lider_atual != lider:
                return
            ts = await self.relogio.evento_local()
            self.registro.registrar(
                "LIDER_NAO_RESPONDEU", ts, {"liderAtual": lider, "agencia": self.id_agencia}
            )
            self.lider_atual = None
            await self.iniciar_eleicao()

    async def _laco_heartbeat(self) -> None:
        while True:
            await asyncio.sleep(self.intervalo_s)
            try:
                await self.verificar_lider()
            except Exception as erro:  # o heartbeat nunca pode morrer em silencio
                print(f"[Bully] erro no heartbeat: {erro!r}", flush=True)

    def iniciar_heartbeat(self) -> None:
        self._tarefa_heartbeat = asyncio.create_task(self._laco_heartbeat())

    async def iniciar(self, atraso_s: float = 0.5) -> None:
        """Eleicao inicial + heartbeat. Chamado em segundo plano na subida.

        O atraso da tempo de o uvicorn comecar a aceitar conexoes antes de a agencia
        perguntar as outras - senao uma maior que responda com uma eleicao propria
        encontraria esta agencia ainda sem ouvir a porta.
        """
        await asyncio.sleep(atraso_s)
        await self.iniciar_eleicao()
        self.iniciar_heartbeat()

    async def encerrar(self) -> None:
        for tarefa in [self._tarefa_heartbeat, *self._tarefas]:
            if tarefa is not None:
                tarefa.cancel()
        await self._cliente.aclose()
