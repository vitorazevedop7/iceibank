#!/bin/sh
# Cria, dentro do LocalStack, os recursos "AWS" do ICEIBank (Sprint 4, Parte F):
# topico SNS, fila SQS, inscricao, bucket S3, tabela DynamoDB, papel IAM, as duas
# funcoes Lambda, a ligacao fila -> Lambda e o API Gateway da consulta.
#
# O LocalStack nao guarda estado entre reinicios. Este script e montado em
# /etc/localstack/init/ready.d, entao RODA SOZINHO toda vez que o LocalStack fica
# pronto. Para rodar a mao (e idempotente: se ja criou, nao faz nada):
#     docker compose exec localstack sh /scripts/init.sh
set -e
CONTA=000000000000
REGIAO=us-east-1
API_ID=iceibank   # id fixo do API Gateway (tag _custom_id_ do LocalStack)

if awslocal lambda get-function --function-name gerar-comprovante >/dev/null 2>&1; then
  echo "Recursos do ICEIBank ja existem; nada a fazer."
  exit 0
fi

echo "Empacotando as funcoes (um .zip por funcao, com o handler.py na raiz)..."
mkdir -p /tmp/iceibank
for f in gerar-comprovante consultar-comprovante; do
  python3 -c "import sys,zipfile; z=zipfile.ZipFile(sys.argv[1],'w'); z.write(sys.argv[2],'handler.py'); z.close()" \
    /tmp/iceibank/$f.zip /serverless/$f/handler.py
done

echo "Criando topico SNS, fila SQS e a inscricao entre eles..."
awslocal sns create-topic --name iceibank-transferencias-concluidas >/dev/null
awslocal sqs create-queue --queue-name comprovantes >/dev/null
awslocal sns subscribe \
  --topic-arn arn:aws:sns:$REGIAO:$CONTA:iceibank-transferencias-concluidas \
  --protocol sqs \
  --notification-endpoint arn:aws:sqs:$REGIAO:$CONTA:comprovantes \
  --attributes RawMessageDelivery=true >/dev/null

echo "Criando bucket S3 e tabela DynamoDB..."
awslocal s3 mb s3://iceibank-comprovantes >/dev/null
awslocal dynamodb create-table \
  --table-name comprovantes \
  --attribute-definitions AttributeName=txId,AttributeType=S \
  --key-schema AttributeName=txId,KeyType=HASH \
  --billing-mode PAY_PER_REQUEST >/dev/null

echo "Criando o papel (IAM) e as funcoes Lambda..."
awslocal iam create-role \
  --role-name lambda-role \
  --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"lambda.amazonaws.com"},"Action":"sts:AssumeRole"}]}' >/dev/null
for f in gerar-comprovante consultar-comprovante; do
  awslocal lambda create-function \
    --function-name $f \
    --runtime python3.12 \
    --handler handler.handler \
    --role arn:aws:iam::$CONTA:role/lambda-role \
    --zip-file fileb:///tmp/iceibank/$f.zip \
    --timeout 10 \
    --environment "Variables={BUCKET=iceibank-comprovantes,TABELA=comprovantes}" >/dev/null
  awslocal lambda wait function-active-v2 --function-name $f
done

echo "Ligando a fila a funcao gerar-comprovante (event source mapping)..."
awslocal lambda create-event-source-mapping \
  --function-name gerar-comprovante \
  --event-source-arn arn:aws:sqs:$REGIAO:$CONTA:comprovantes \
  --batch-size 5 \
  --function-response-types ReportBatchItemFailures >/dev/null

echo "Expondo consultar-comprovante no API Gateway: GET /comprovantes/{txId}..."
awslocal apigateway create-rest-api --name iceibank-comprovantes --tags _custom_id_=$API_ID >/dev/null
RAIZ=$(awslocal apigateway get-resources --rest-api-id $API_ID --query 'items[?path==`/`].id' --output text)
R1=$(awslocal apigateway create-resource --rest-api-id $API_ID --parent-id "$RAIZ" --path-part comprovantes --query id --output text)
R2=$(awslocal apigateway create-resource --rest-api-id $API_ID --parent-id "$R1" --path-part '{txId}' --query id --output text)
awslocal apigateway put-method --rest-api-id $API_ID --resource-id "$R2" \
  --http-method GET --authorization-type NONE \
  --request-parameters method.request.path.txId=true >/dev/null
awslocal apigateway put-integration --rest-api-id $API_ID --resource-id "$R2" \
  --http-method GET --type AWS_PROXY --integration-http-method POST \
  --uri arn:aws:apigateway:$REGIAO:lambda:path/2015-03-31/functions/arn:aws:lambda:$REGIAO:$CONTA:function:consultar-comprovante/invocations >/dev/null
awslocal lambda add-permission --function-name consultar-comprovante \
  --statement-id apigateway --action lambda:InvokeFunction --principal apigateway.amazonaws.com \
  --source-arn "arn:aws:execute-api:$REGIAO:$CONTA:$API_ID/*/GET/comprovantes/*" >/dev/null
awslocal apigateway create-deployment --rest-api-id $API_ID --stage-name prod >/dev/null

echo "Pronto. Consulta de comprovante:"
echo "  http://localhost:4566/_aws/execute-api/$API_ID/prod/comprovantes/<txId>"
