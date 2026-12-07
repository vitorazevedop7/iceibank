"""Lambda "gerar-comprovante" (Sprint 4, Parte F).

Acionada por uma fila SQS. Cada mensagem e o resultado de uma transferencia,
publicado pela agencia coordenadora no topico SNS. Para cada uma:
  1. grava o comprovante (JSON) no bucket S3;
  2. registra um indice no DynamoDB, com chave txId.

SQS entrega "pelo menos uma vez", entao a funcao e IDEMPOTENTE: a chave do objeto
no S3 e o txId (regravar o mesmo comprovante nao cria um segundo) e o registro no
DynamoDB so e criado se ainda nao existir (attribute_not_exists).

Falhas parciais: se uma mensagem do lote falhar, so ela volta para a fila
(batchItemFailures); as outras do lote nao sao reprocessadas.

O boto3 ja vem no runtime Python da Lambda: o .zip so precisa deste arquivo. No
LocalStack, o endpoint vem de AWS_ENDPOINT_URL, que ele define na Lambda.
"""

import json
import os
from datetime import datetime, timezone
from decimal import Decimal

import boto3
from botocore.config import Config
from botocore.exceptions import ClientError

BUCKET = os.getenv("BUCKET", "iceibank-comprovantes")
TABELA = os.getenv("TABELA", "comprovantes")

# path-style: necessario para o S3 funcionar contra um endpoint local.
s3 = boto3.client("s3", config=Config(s3={"addressing_style": "path"}))
tabela = boto3.resource("dynamodb").Table(TABELA)


def ler_evento(corpo: str) -> dict:
    externo = json.loads(corpo)
    # Sem "raw message delivery", o SNS embrulha o evento num envelope com o campo Message.
    return json.loads(externo["Message"]) if "Message" in externo else externo


def handler(event, context):
    falhas = []
    for registro in event["Records"]:
        try:
            ev = ler_evento(registro["body"])
            comprovante = {
                **ev,
                "emitidoEm": datetime.now(timezone.utc).isoformat(),
                "mensagem": "Transferencia concluida."
                if ev["resultado"] == "COMMIT"
                else "Transferencia nao realizada.",
            }
            s3.put_object(
                Bucket=BUCKET,
                Key=f"comprovantes/{ev['txId']}.json",
                Body=json.dumps(comprovante, ensure_ascii=False).encode("utf-8"),
                ContentType="application/json",
            )
            try:
                tabela.put_item(
                    Item={
                        "txId": ev["txId"],
                        "resultado": ev["resultado"],
                        "valor": Decimal(str(ev["valor"])),
                        "idOrigem": ev["idOrigem"],
                        "idDestino": ev["idDestino"],
                        "coordenador": ev.get("coordenador"),
                        "emitidoEm": comprovante["emitidoEm"],
                    },
                    # Reentrega da mesma mensagem: o indice ja existe, ignora.
                    ConditionExpression="attribute_not_exists(txId)",
                )
            except ClientError as erro:
                if erro.response["Error"]["Code"] != "ConditionalCheckFailedException":
                    raise
                print(f"comprovante {ev['txId']} ja registrado (mensagem repetida)")
        except Exception as erro:  # noqa: BLE001 - qualquer falha devolve so esta mensagem
            print(f"falha ao processar {registro.get('messageId')}: {erro!r}")
            falhas.append({"itemIdentifier": registro["messageId"]})
    return {"batchItemFailures": falhas}
