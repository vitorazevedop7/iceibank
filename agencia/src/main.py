"""Ponto de entrada da agencia: cria o app FastAPI, monta o estado do processo e sobe o uvicorn.

Uma unica base de codigo executada 3 vezes com AGENCIA_ID diferente forma as 3
agencias do ICEIBank. O estado (contas, relogio, log) e por processo - e disso que
depende a ideia de particao.
"""

import asyncio
import os
from concurrent.futures import ThreadPoolExecutor
import sys
from contextlib import asynccontextmanager

from fastapi import FastAPI, Request
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import JSONResponse

from src import config
from src.controllers import transferencias_controller
from src.routes import router
from src.services import Mensageria, RegistroEventos, RelogioVetorial, ServicoBully
from src.services.armazenamento import EstadoDuravel
from src.services.coordenador import Coordenador
from src.services.eventos_nuvem import EventosNuvem
from src.services.participante import Participante


def criar_app(id_agencia: int) -> FastAPI:
    @asynccontextmanager
    async def ciclo_de_vida(app: FastAPI):
        # Sprint 4: o httpx resolve nomes (DNS) em threads do executor padrao do
        # asyncio, que tem poucas (min(32, CPUs + 4)). Em containers, a busca pelo
        # nome de uma agencia PARADA demora para falhar e a thread fica presa mesmo
        # depois do timeout da requisicao. Com o Bully, o 2PC e a reentrega batendo
        # na agencia parada, o pool esgotava e ate as chamadas para agencias vivas
        # estouravam o timeout. Um pool maior da folga para isso.
        asyncio.get_running_loop().set_default_executor(
            ThreadPoolExecutor(max_workers=64, thread_name_prefix="dns")
        )
        # Conecta ao RabbitMQ, declara a topologia e comeca a consumir a fila desta
        # agencia antes de aceitar a primeira requisicao HTTP. O consumidor roda no
        # mesmo event loop do uvicorn.
        # Sprint 4: a transferencia entre agencias passou a usar 2PC, e o RabbitMQ
        # deixou de ser obrigatorio. Se RABBITMQ_URL estiver definida, o consumidor
        # do Sprint 2 continua no ar para escoar creditos antigos da fila (e a
        # dead-letter queue continua valendo); sem ela, a agencia sobe sem broker.
        mensageria = None
        if config.RABBITMQ_URL:
            try:
                mensageria = Mensageria(config.RABBITMQ_URL, config.NUMERO_AGENCIAS)
                await mensageria.conectar()

                async def tratar_credito(corpo: dict, reentrega: bool) -> None:
                    await transferencias_controller.processar_credito_remoto(
                        corpo, app.state, reentrega
                    )

                await mensageria.consumir(id_agencia, tratar_credito)
                print(f"[Agencia {id_agencia}] consumindo a fila fila-agencia-{id_agencia}", flush=True)
            except Exception as erro:
                mensageria = None
                print(f"[Agencia {id_agencia}] RabbitMQ indisponivel ({erro!r}); seguindo sem ele", flush=True)
        app.state.mensageria = mensageria

        # Sprint 3: eleicao inicial + heartbeat. Roda em segundo plano porque o
        # uvicorn so comeca a aceitar conexoes depois que este trecho chega ao yield.
        # Sprint 4: recuperacao ANTES de aceitar requisicoes - decide o destino das
        # transacoes que esta agencia coordenava quando caiu (aborto presumido).
        abortadas = app.state.coordenador.recuperar()
        await app.state.coordenador.registrar_recuperacao(abortadas)
        # Reentrega de decisoes pendentes e consulta de quem esta em duvida.
        app.state.coordenador.iniciar_reentrega()
        app.state.participante.iniciar_resolucao()

        bully = app.state.bully
        tarefa_bully = asyncio.create_task(bully.iniciar())
        print(
            f"[Agencia {id_agencia}] Bully: heartbeat a cada {config.BULLY_INTERVALO_MS} ms, "
            f"timeout {config.BULLY_TIMEOUT_MS} ms",
            flush=True,
        )
        yield
        tarefa_bully.cancel()
        await bully.encerrar()
        await app.state.participante.encerrar()
        await app.state.coordenador.encerrar()
        if mensageria is not None:
            await mensageria.fechar()

    app = FastAPI(
        title=f"ICEIBank - Agencia {id_agencia}",
        description=(
            "Sprint 3: API REST/MVC com relogio vetorial, mensageria via RabbitMQ, eleicao de lider (Bully), "
            "sincronizacao offline-first, particionamento de contas e autenticacao JWT."
        ),
        version="3.0.0",
        lifespan=ciclo_de_vida,
    )

    # O frontend (Vite) roda em outra origem e precisa falar com as 3 agencias.
    app.add_middleware(
        CORSMiddleware,
        allow_origins=["*"],
        allow_methods=["*"],
        allow_headers=["*"],
    )

    # Estado do processo - equivalente ao app.locals do exemplo em Express.
    app.state.id_agencia = id_agencia
    app.state.relogio = RelogioVetorial(id_agencia, config.NUMERO_AGENCIAS)
    app.state.registro = RegistroEventos(f"agencia-{id_agencia}")
    # Sprint 4: contas, reservas e transacoes vivem no estado duravel (disco).
    # app.state.contas aponta para o MESMO dicionario, entao o codigo dos sprints
    # anteriores continua funcionando; quem altera saldo chama persistencia.salvar().
    app.state.persistencia = EstadoDuravel(id_agencia)
    app.state.contas = app.state.persistencia.contas
    app.state.idempotencia = {}
    app.state.bully = ServicoBully(
        id_agencia,
        config.AGENCIAS,
        app.state.relogio,
        app.state.registro,
        timeout_ms=config.BULLY_TIMEOUT_MS,
        intervalo_heartbeat_ms=config.BULLY_INTERVALO_MS,
    )

    app.state.participante = Participante(
        id_agencia, app.state.relogio, app.state.registro, app.state.persistencia
    )

    # Parte F: notificacao do resultado na nuvem (SNS), so se SNS_TOPIC_ARN existir.
    app.state.eventos_nuvem = EventosNuvem(id_agencia, app.state.relogio, app.state.registro)
    app.state.coordenador = Coordenador(
        id_agencia,
        app.state.relogio,
        app.state.registro,
        app.state.persistencia,
        eventos_nuvem=app.state.eventos_nuvem,
    )

    app.include_router(router)

    @app.exception_handler(500)
    async def erro_interno(request: Request, exc: Exception):
        return JSONResponse(status_code=500, content={"erro": "Erro interno da agencia."})

    return app


if not config.TOKEN_INTERNO:
    print(
        "Defina TOKEN_INTERNO (segredo compartilhado entre as agencias), no arquivo "
        "agencia/.env, no terminal ou no .env do docker compose.",
        file=sys.stderr,
    )
    sys.exit(1)

_id_agencia = int(os.getenv("AGENCIA_ID", "0"))
if not any(a["id"] == _id_agencia for a in config.AGENCIAS):
    print(f"Agencia {_id_agencia} nao configurada em config.py", file=sys.stderr)
    sys.exit(1)

app = criar_app(_id_agencia)


if __name__ == "__main__":
    import uvicorn

    porta = config.PORTA_BASE + _id_agencia
    print(f"[Agencia {_id_agencia}] ouvindo na porta {porta}", flush=True)
    # Um unico worker: o estado das contas e o relogio vivem na memoria do processo.
    uvicorn.run(app, host="0.0.0.0", port=porta, workers=1, log_level="warning")
