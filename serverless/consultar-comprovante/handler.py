"""Lambda "consultar-comprovante" (Sprint 4, Parte F), exposta pelo API Gateway.

    GET /comprovantes/{txId}

- procura o txId no indice do DynamoDB; se nao existir, responde 404;
- se existir, le o comprovante completo no S3 e o devolve (200);
- se o indice existe mas o objeto no S3 nao, devolve o que ha no indice (com um
  aviso), em vez de falhar.

Integracao "proxy" (AWS_PROXY): o API Gateway entrega a requisicao inteira em
`event` e espera de volta {statusCode, headers, body}.
"""

import json
import os
from decimal import Decimal

import boto3
from botocore.config import Config
from botocore.exceptions import ClientError

BUCKET = os.getenv("BUCKET", "iceibank-comprovantes")
TABELA = os.getenv("TABELA", "comprovantes")

s3 = boto3.client("s3", config=Config(s3={"addressing_style": "path"}))
tabela = boto3.resource("dynamodb").Table(TABELA)


def _json(valor):
    if isinstance(valor, Decimal):
        return int(valor) if valor == valor.to_integral_value() else float(valor)
    raise TypeError(type(valor).__name__)


def resposta(status: int, corpo: dict) -> dict:
    return {
        "statusCode": status,
        "headers": {"Content-Type": "application/json", "Access-Control-Allow-Origin": "*"},
        "body": json.dumps(corpo, ensure_ascii=False, default=_json),
    }


def handler(event, context):
    tx_id = (event.get("pathParameters") or {}).get("txId")
    if not tx_id:
        return resposta(400, {"erro": "Informe o txId: GET /comprovantes/{txId}."})

    item = tabela.get_item(Key={"txId": tx_id}).get("Item")
    if item is None:
        return resposta(404, {"erro": f"Comprovante da transacao {tx_id} nao encontrado.", "txId": tx_id})

    try:
        objeto = s3.get_object(Bucket=BUCKET, Key=f"comprovantes/{tx_id}.json")
        comprovante = json.loads(objeto["Body"].read())
    except ClientError:
        comprovante = {**item, "aviso": "comprovante completo indisponivel no S3; exibindo o indice."}
    return resposta(200, comprovante)
