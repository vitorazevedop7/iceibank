"""Sprint 4, Parte F - publica na nuvem (SNS) o resultado de cada transferencia.

A coordenadora chama publicar() em segundo plano logo depois de GRAVAR a decisao
(e de novo, pelo outbox, enquanto o evento nao for confirmado - ver
coordenador.py). E uma notificacao FORA do caminho critico do 2PC: timeout curto,
e uma falha so e registrada no log. Se a nuvem
estiver fora do ar, a transferencia conclui do mesmo jeito; so o comprovante deixa
de ser gerado.

So fica ativo se SNS_TOPIC_ARN estiver definido. O endpoint vem de
AWS_ENDPOINT_URL (ex.: http://localstack:4566), lido pelo proprio boto3; sem ela,
o boto3 fala com a AWS real.

O boto3 e sincrono: a chamada roda numa thread (asyncio.to_thread) para nao travar
o event loop onde vivem o Bully, o 2PC e as requisicoes HTTP.
"""

import asyncio
import json
import os

TOPICO = os.getenv("SNS_TOPIC_ARN", "")
TIMEOUT_S = 2


def _criar_cliente():
    import boto3
    from botocore.config import Config

    return boto3.client(
        "sns",
        config=Config(
            connect_timeout=TIMEOUT_S,
            read_timeout=TIMEOUT_S,
            retries={"max_attempts": 1, "mode": "standard"},
        ),
    )


def montar_evento(coord: dict, id_agencia: int) -> dict:
    return {
        "txId": coord["txId"],
        "resultado": coord["decisao"],  # COMMIT ou ABORT
        "idOrigem": coord["idOrigem"],
        "idDestino": coord["idDestino"],
        "valor": coord["valor"],
        "coordenador": id_agencia,
        "decididaEm": coord.get("decididaEm"),
    }


class EventosNuvem:
    def __init__(self, id_agencia: int, relogio, registro, topico: str = TOPICO) -> None:
        self.id_agencia = id_agencia
        self.relogio = relogio
        self.registro = registro
        self.topico = topico
        self._cliente = _criar_cliente() if topico else None
        # txIds cuja falha ja foi registrada: o outbox tenta de novo a cada poucos
        # segundos, e registrar toda tentativa inundaria o log.
        self._falhas_avisadas: set[str] = set()

    @property
    def ativo(self) -> bool:
        return self._cliente is not None

    async def publicar(self, coord: dict, via_outbox: bool = False) -> bool:
        evento = montar_evento(coord, self.id_agencia)
        try:
            await asyncio.wait_for(
                asyncio.to_thread(
                    self._cliente.publish, TopicArn=self.topico, Message=json.dumps(evento)
                ),
                timeout=TIMEOUT_S + 1,
            )
        except Exception as erro:
            if coord["txId"] in self._falhas_avisadas:
                return False
            self._falhas_avisadas.add(coord["txId"])
            ts = await self.relogio.evento_local()
            self.registro.registrar(
                "NUVEM_PUBLICACAO_FALHOU", ts, {"txId": coord["txId"], "erro": type(erro).__name__}
            )
            return False
        self._falhas_avisadas.discard(coord["txId"])
        ts = await self.relogio.evento_local()
        self.registro.registrar(
            "NUVEM_EVENTO_PUBLICADO", ts, {"txId": coord["txId"], "viaOutbox": via_outbox}
        )
        return True
