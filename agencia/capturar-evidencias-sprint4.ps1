# Captura das evidencias do Sprint 4 (Windows / PowerShell + Docker Desktop).
#
# Executa cada cenario do roteiro com docker compose e tira o print da tela inteira,
# com a data (Get-Date) visivel no topo. Deixe esta janela do PowerShell maximizada
# e nao mexa no computador enquanto ele roda.
#
# Uso (dentro de iceibank\agencia, com o venv criado e o .env na raiz do repositorio):
#   powershell -ExecutionPolicy Bypass -File .\capturar-evidencias-sprint4.ps1 base
#   powershell -ExecutionPolicy Bypass -File .\capturar-evidencias-sprint4.ps1 2pc
#   powershell -ExecutionPolicy Bypass -File .\capturar-evidencias-sprint4.ps1 participante
#   powershell -ExecutionPolicy Bypass -File .\capturar-evidencias-sprint4.ps1 coordenador
#   powershell -ExecutionPolicy Bypass -File .\capturar-evidencias-sprint4.ps1 commit-apos-queda
#   powershell -ExecutionPolicy Bypass -File .\capturar-evidencias-sprint4.ps1 bloqueio
#   powershell -ExecutionPolicy Bypass -File .\capturar-evidencias-sprint4.ps1 nuvem
#
# "base" recria tudo do zero (apaga os volumes). Os demais reaproveitam as contas.
# "nuvem" exige LOCALSTACK_AUTH_TOKEN e SNS_TOPIC_ARN no .env.

param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('base', '2pc', 'participante', 'coordenador', 'commit-apos-queda', 'bloqueio', 'nuvem')]
    [string]$Cenario,
    # Para testar o script: nao pede Enter, nao tira print e/ou grava em outra pasta.
    [switch]$SemPausa,
    [switch]$SemPrint,
    [string]$Destino
)

$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot
$Raiz = Split-Path $PSScriptRoot -Parent

$Python = Join-Path $PSScriptRoot 'venv\Scripts\python.exe'
if ($env:ICEIBANK_PYTHON) { $Python = $env:ICEIBANK_PYTHON } elseif (-not (Test-Path $Python)) { $Python = 'python' }
if (-not (Test-Path (Join-Path $Raiz '.env'))) { Write-Host "ERRO: crie o .env na raiz (modelo em .env.example)"; exit 1 }

$Evid = if ($Destino) { $Destino } else { Join-Path $Raiz 'evidencias\sprint4' }
New-Item -ItemType Directory -Force $Evid | Out-Null
function Url($id) { "http://127.0.0.1:$(4000 + $id)" }
$ApiComprovantes = 'http://localhost:4566/_aws/execute-api/iceibank/prod/comprovantes'

$env:PYTHONIOENCODING = 'utf-8'
[Console]::OutputEncoding = [Text.Encoding]::UTF8

# Le uma variavel do .env da raiz (TOKEN_INTERNO, LOCALSTACK_AUTH_TOKEN...).
function LerEnv($nome) {
    $linha = Get-Content (Join-Path $Raiz '.env') | Where-Object { $_ -match "^$nome=" } | Select-Object -First 1
    if ($linha) { return $linha.Substring($nome.Length + 1).Trim() }
    return ''
}
$TokenInterno = LerEnv 'TOKEN_INTERNO'

function Titulo($texto) { Write-Host "`n$texto" -ForegroundColor Cyan }
function Aviso($texto) { Write-Host $texto -ForegroundColor Yellow }

function Etapa($texto) {
    Clear-Host
    Write-Host ('=' * 78) -ForegroundColor Blue
    Write-Host " ICEIBank - Sprint 4 | $texto" -ForegroundColor Blue
    Write-Host "   PS> Get-Date  ->  $(Get-Date)"
    Write-Host ('=' * 78) -ForegroundColor Blue
}

function Capturar($arquivo) {
    if ($SemPrint) { Write-Host ">> (sem print) $arquivo" -ForegroundColor DarkGray; return }
    Start-Sleep -Milliseconds 1200
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    $tela = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
    $imagem = New-Object System.Drawing.Bitmap $tela.Width, $tela.Height
    $g = [System.Drawing.Graphics]::FromImage($imagem)
    $g.CopyFromScreen($tela.Location, [System.Drawing.Point]::Empty, $tela.Size)
    $imagem.Save((Join-Path $Evid $arquivo), [System.Drawing.Imaging.ImageFormat]::Png)
    $g.Dispose(); $imagem.Dispose()
    Write-Host ">> evidencia salva: evidencias\sprint4\$arquivo" -ForegroundColor Green
}

# docker compose sem poluir a tela com o progresso (que vai para o stderr).
function Compose {
    $antes = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    Push-Location $Raiz
    try { & docker compose @args 2>&1 | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] } }
    finally { Pop-Location; $ErrorActionPreference = $antes }
}

function Requisicao($metodo, $url, $corpo, $token, $cabecalhos = @{}) {
    # Devolve status e corpo mesmo em 4xx/5xx (o Invoke-RestMethod do PowerShell 5.1
    # lanca excecao e descarta o corpo).
    Add-Type -AssemblyName System.Net.Http
    $cliente = New-Object System.Net.Http.HttpClient
    $cliente.Timeout = [TimeSpan]::FromSeconds(30)
    $msg = New-Object System.Net.Http.HttpRequestMessage ([System.Net.Http.HttpMethod]::new($metodo)), $url
    if ($token) { $msg.Headers.Add('Authorization', "Bearer $token") }
    foreach ($k in $cabecalhos.Keys) { $msg.Headers.Add($k, $cabecalhos[$k]) }
    if ($corpo) { $msg.Content = New-Object System.Net.Http.StringContent (($corpo | ConvertTo-Json -Compress)), ([Text.Encoding]::UTF8), 'application/json' }
    try {
        $resposta = $cliente.SendAsync($msg).Result
        return [pscustomobject]@{ Status = [int]$resposta.StatusCode; Corpo = $resposta.Content.ReadAsStringAsync().Result }
    } catch {
        return [pscustomobject]@{ Status = 0; Corpo = 'sem resposta (fora do ar)' }
    }
}

function Mostrar($comando, $r, [int]$max = 400) {
    $corpo = $r.Corpo
    if ($corpo.Length -gt $max) { $corpo = $corpo.Substring(0, $max) + '...' }
    Write-Host "   PS> $comando"
    $cor = if ($r.Status -ge 200 -and $r.Status -lt 300) { 'Green' } else { 'Yellow' }
    Write-Host "       HTTP $($r.Status)  $corpo" -ForegroundColor $cor
}

function EsperarAgencias {
    for ($i = 0; $i -lt 60; $i++) {
        $ok = $true
        foreach ($id in 0, 1, 2) {
            $r = Requisicao 'GET' "$(Url $id)/bully/lider"
            if ($r.Status -ne 200 -or ($r.Corpo | ConvertFrom-Json).liderAtual -ne 2) { $ok = $false }
        }
        if ($ok) { return }
        Start-Sleep -Milliseconds 500
    }
    Write-Host 'ERRO: as agencias nao convergiram para a lider 2. Veja docker compose logs.'; exit 1
}

$Tokens = @{}
function Login {
    foreach ($u in @(@{ n = 'ana'; a = 0 }, @{ n = 'bruno'; a = 1 }, @{ n = 'carla'; a = 2 })) {
        $r = Requisicao 'POST' "$(Url $u.a)/auth/login" @{ usuario = $u.n; senha = 'senha123' }
        $Tokens[$u.a] = ($r.Corpo | ConvertFrom-Json).access_token
    }
}

function GarantirContas {
    Login
    $r = Requisicao 'POST' "$(Url 0)/contas" @{ id = 0; nomeAluno = 'Ana'; saldoInicial = 1000 } $Tokens[0]
    $r = Requisicao 'POST' "$(Url 1)/contas" @{ id = 1; nomeAluno = 'Bruno'; saldoInicial = 500 } $Tokens[1]
    $r = Requisicao 'POST' "$(Url 2)/contas" @{ id = 2; nomeAluno = 'Carla'; saldoInicial = 300 } $Tokens[2]
}

function Conta($id) {
    $r = Requisicao 'GET' "$(Url $id)/contas/$id" $null $Tokens[$id]
    Mostrar "Invoke-RestMethod $(Url $id)/contas/$id" $r 160
    if ($r.Status -eq 200) { return ($r.Corpo | ConvertFrom-Json) }
}

function Transferir($origem, $destino, $valor, $pelaAgencia = 0) {
    $r = Requisicao 'POST' "$(Url $pelaAgencia)/transferencias" @{ idOrigem = $origem; idDestino = $destino; valor = $valor } $Tokens[$origem]
    Mostrar "POST $(Url $pelaAgencia)/transferencias {idOrigem:$origem, idDestino:$destino, valor:$valor}" $r 330
    return $r
}

function Eventos($servicos, $padrao, [int]$ultimos = 12) {
    Compose logs --no-color @servicos | Select-String -Pattern $padrao | Select-Object -Last $ultimos |
        ForEach-Object { '     ' + $_.Line.Substring(0, [Math]::Min(150, $_.Line.Length)) }
}

function Transacoes {
    Write-Host '   PS> python transacoes.py'
    & $Python transacoes.py | ForEach-Object { "     $_" }
}

function RecriarComFalha($id, $ponto) {
    Compose down | Out-Null
    Set-Item "Env:FALHA_2PC_$id" $ponto
    Compose up -d | Out-Null
    EsperarAgencias
    # O marcador fica no volume: apaga o de uma execucao anterior do mesmo cenario.
    Compose exec "agencia-$id" sh -c 'rm -f /dados/falha-*' | Out-Null
}

function LimparFalhas {
    foreach ($id in 0, 1, 2) { Remove-Item "Env:FALHA_2PC_$id" -ErrorAction SilentlyContinue }
    Compose up -d | Out-Null
    EsperarAgencias
}

function Preparar {
    Clear-Host
    Aviso 'Maximize esta janela e nao mexa no computador ate o fim.'
    if (-not $SemPausa) { Read-Host 'Enter para comecar (Ctrl+C para cancelar)' | Out-Null }
}

try {
    Preparar
    switch ($Cenario) {
        'base' {
            Compose down -v | Out-Null
            Compose up --build -d | Out-Null
            EsperarAgencias
            Etapa 'Parte A - as 3 agencias em containers'
            Write-Host '   PS> docker compose ps'
            Compose ps --format 'table {{.Name}}\t{{.Status}}\t{{.Ports}}' | ForEach-Object { "     $_" }
            Titulo 'Lider eleita pelo Bully em cada agencia:'
            foreach ($id in 0, 1, 2) { Mostrar "Invoke-RestMethod $(Url $id)/bully/lider" (Requisicao 'GET' "$(Url $id)/bully/lider") }
            Capturar 'compose-up.png'

            Etapa 'Parte A - persistencia: a conta sobrevive ao reinicio do container'
            Login
            Mostrar 'POST /contas {id:0, nomeAluno:Ana, saldoInicial:1000}' (Requisicao 'POST' "$(Url 0)/contas" @{ id = 0; nomeAluno = 'Ana'; saldoInicial = 1000 } $Tokens[0])
            Mostrar 'POST /contas/0/depositar {valor:250}' (Requisicao 'POST' "$(Url 0)/contas/0/depositar" @{ valor = 250 } $Tokens[0])
            $null = Conta 0
            Titulo '   PS> docker compose restart agencia-0'
            Compose restart agencia-0 | Out-Null
            EsperarAgencias
            Compose ps agencia-0 --format '{{.Name}}  {{.Status}}' | ForEach-Object { "     $_" }
            Titulo 'Depois do reinicio (estado lido do volume dados-0):'
            $null = Conta 0
            Capturar 'persistencia-volume.png'

            Etapa 'Parte A - rotas internas protegidas pelo token compartilhado'
            Mostrar 'Invoke-RestMethod http://localhost:4000/2pc/transacoes   (sem token)' (Requisicao 'GET' "$(Url 0)/2pc/transacoes")
            Mostrar 'POST http://localhost:4000/2pc/preparar   (sem token)' (Requisicao 'POST' "$(Url 0)/2pc/preparar" @{ txId = 'x'; operacao = @{ tipo = 'DEBITO'; idConta = 0; valor = 1 }; coordenador = 2 })
            Mostrar 'POST http://localhost:4000/bully/eleicao   (token errado)' (Requisicao 'POST' "$(Url 0)/bully/eleicao" @{ origemId = 0; vetorEnvio = @(0, 0, 0) } $null @{ 'x-token-interno' = 'chute' })
            Mostrar 'Invoke-RestMethod http://localhost:4000/2pc/transacoes -Headers @{x-token-interno=...}' (Requisicao 'GET' "$(Url 0)/2pc/transacoes" $null $null @{ 'x-token-interno' = $TokenInterno }) 250
            Mostrar 'Invoke-RestMethod http://localhost:4000/bully/lider   (continua publica, o app usa)' (Requisicao 'GET' "$(Url 0)/bully/lider")
            Capturar 'token-interno-401.png'
        }
        '2pc' {
            EsperarAgencias
            GarantirContas
            Etapa 'Parte C - transferencia entre agencias com 2PC (COMMIT)'
            $a = Conta 0; $b = Conta 1
            Titulo 'Transferencia pedida a Agencia 0 (nao e a lider): ela encaminha a lider (2), que coordena.'
            $r = Transferir 0 1 100 0
            $null = Conta 0; $null = Conta 1
            Titulo 'Logs (docker compose logs): fase 1 (PREPARAR/VOTO) e fase 2 (DECISAO/APLICADO)'
            Eventos @('agencia-0', 'agencia-1', 'agencia-2') '2PC_' 11
            Capturar '2pc-commit.png'

            Etapa 'Parte C - transferencia abortada (saldo insuficiente): nenhum efeito residual'
            $null = Conta 0; $null = Conta 1
            $r = Transferir 0 1 999999 0
            Titulo 'Depois: saldos iguais e nada reservado'
            $null = Conta 0; $null = Conta 1
            Titulo 'Logs:'
            Eventos @('agencia-0', 'agencia-1', 'agencia-2') '2PC_' 8
            Titulo 'Conta de destino inexistente (o caso em que o Sprint 2 perdia o dinheiro):'
            $r = Transferir 0 99 10 0
            $null = Conta 0
            Capturar '2pc-abort.png'

            Etapa 'Parte E - estado das transacoes em cada agencia (transacoes.py)'
            Transacoes
            Capturar 'transacoes-js.png'
        }
        'participante' {
            RecriarComFalha 0 'participante-apos-votar'
            GarantirContas
            Etapa 'Parte D, cenario 2 - participante cai depois de votar SIM'
            Write-Host '   FALHA_2PC_0=participante-apos-votar  (a Agencia 0 grava a promessa e cai antes de responder)'
            $null = Conta 0
            $r = Transferir 0 1 50 1
            Aviso '   ... aguardando o Docker reiniciar a Agencia 0 e ela consultar o coordenador'
            Start-Sleep -Seconds 12
            Compose ps agencia-0 --format '{{.Name}}  {{.Status}}' | ForEach-Object { "     $_" }
            Titulo 'Agencia 0 (participante que caiu):'
            Eventos @('agencia-0') 'FALHA INJETADA|2PC_' 4
            Titulo 'Agencia 2 (coordenadora):'
            Eventos @('agencia-2') '2PC_(VOTO_TIMEOUT|DECISAO_ABORT|CONCLUIDA)' 3
            $null = Conta 0
            Transacoes | Select-Object -Last 2
            Capturar 'falha-participante.png'
            LimparFalhas
        }
        'coordenador' {
            RecriarComFalha 2 'coordenador-antes-de-decidir'
            GarantirContas
            Etapa 'Parte D, cenario 3 - coordenador cai antes de decidir (aborto presumido)'
            Write-Host '   FALHA_2PC_2=coordenador-antes-de-decidir'
            $r = Transferir 0 1 100 0
            Titulo 'Logo apos a queda: o participante votou SIM e esta em duvida (dinheiro reservado)'
            $null = Conta 0
            Aviso '   ... aguardando o Docker reiniciar a lider e os participantes consultarem'
            Start-Sleep -Seconds 12
            Titulo 'Agencia 2 (coordenadora):'
            Eventos @('agencia-2') 'FALHA INJETADA|2PC_ABORTO_PRESUMIDO|2PC_CONCLUIDA' 3
            Titulo 'Agencias 0 e 1 (participantes):'
            Eventos @('agencia-0', 'agencia-1') '2PC_(BLOQUEADA|RESOLVIDA|ABORT_APLICADO)' 6
            $null = Conta 0
            Transacoes | Select-Object -Last 2
            Capturar 'falha-coordenador.png'
            LimparFalhas
        }
        'commit-apos-queda' {
            RecriarComFalha 2 'coordenador-apos-decidir'
            GarantirContas
            Etapa 'Parte D, cenario 4 - coordenador cai DEPOIS de gravar o COMMIT'
            Write-Host '   FALHA_2PC_2=coordenador-apos-decidir'
            $null = Conta 0; $null = Conta 1
            $r = Transferir 0 1 100 0
            Aviso '   O cliente recebeu erro... mas a decisao COMMIT ja estava no disco da lider.'
            Start-Sleep -Seconds 12
            Eventos @('agencia-2') 'FALHA INJETADA|2PC_DECISAO|2PC_CONCLUIDA' 5
            $null = Conta 0; $null = Conta 1
            Transacoes | Select-Object -Last 2
            Capturar 'falha-coordenador-apos-decidir.png'
            LimparFalhas
        }
        'bloqueio' {
            RecriarComFalha 2 'coordenador-antes-de-decidir'
            GarantirContas
            # Sem reinicio automatico: o coordenador cai e NAO volta.
            $idContainer = (Compose ps -q agencia-2 | Select-Object -First 1)
            docker update --restart=no $idContainer | Out-Null
            Etapa 'Parte D, cenario 5 - o bloqueio do 2PC (coordenador fora do ar)'
            Write-Host '   FALHA_2PC_2=coordenador-antes-de-decidir, com restart desligado na Agencia 2'
            $r = Transferir 0 1 100 0
            Start-Sleep -Seconds 10
            Compose ps -a --format '{{.Name}}  {{.Status}}' | ForEach-Object { "     $_" }
            Titulo 'Participantes bloqueados, sem poder decidir sozinhos:'
            Eventos @('agencia-0', 'agencia-1') '2PC_BLOQUEADA' 2
            $c = Conta 0
            Titulo "Saque de todo o saldo ($($c.saldo)): recusado, parte dele esta reservada (em duvida)"
            Mostrar "POST /contas/0/sacar {valor:$($c.saldo)}" (Requisicao 'POST' "$(Url 0)/contas/0/sacar" @{ valor = $c.saldo } $Tokens[0])
            Transacoes
            Capturar 'bloqueio.png'

            Etapa 'Parte D, cenario 5 - o coordenador volta e o bloqueio termina'
            Write-Host '   PS> docker compose start agencia-2'
            Compose start agencia-2 | Out-Null
            Start-Sleep -Seconds 12
            Eventos @('agencia-0', 'agencia-1', 'agencia-2') '2PC_(ABORTO_PRESUMIDO|RESOLVIDA|ABORT_APLICADO|CONCLUIDA)' 6
            $null = Conta 0
            Transacoes | Select-Object -Last 2
            Capturar 'bloqueio-resolvido.png'
            Compose up -d --force-recreate agencia-2 | Out-Null   # volta o restart: on-failure
            LimparFalhas
        }
        'nuvem' {
            if (-not (LerEnv 'LOCALSTACK_AUTH_TOKEN') -or -not (LerEnv 'SNS_TOPIC_ARN')) {
                Write-Host 'ERRO: defina LOCALSTACK_AUTH_TOKEN e SNS_TOPIC_ARN no .env'; exit 1
            }
            Compose --profile nuvem up --build -d | Out-Null
            EsperarAgencias
            Aviso '   ... aguardando o LocalStack ficar pronto e o init.sh criar os recursos'
            $pronto = $false
            for ($i = 0; $i -lt 120 -and -not $pronto; $i++) {
                $r = Requisicao 'GET' 'http://localhost:4566/_localstack/init/ready'
                if ($r.Status -eq 200 -and ($r.Corpo | ConvertFrom-Json).completed) { $pronto = $true } else { Start-Sleep -Seconds 1 }
            }
            if (-not $pronto) { Write-Host 'ERRO: LocalStack nao ficou pronto. Veja docker compose logs localstack'; exit 1 }
            GarantirContas

            Etapa 'Parte F - LocalStack no ar com os servicos usados'
            Write-Host '   PS> Invoke-RestMethod http://localhost:4566/_localstack/health'
            $saude = (Requisicao 'GET' 'http://localhost:4566/_localstack/health').Corpo | ConvertFrom-Json
            Write-Host "     edition: $($saude.edition)   version: $($saude.version)"
            foreach ($s in 'sns', 'sqs', 'lambda', 's3', 'dynamodb', 'apigateway', 'iam') {
                Write-Host ("     {0,-11} {1}" -f $s, $saude.services.$s)
            }
            Titulo 'Recursos criados pelo localstack/init.sh:'
            Compose exec localstack awslocal lambda list-functions --query 'Functions[].FunctionName' --output text | ForEach-Object { "     lambda:  $_" }
            Compose exec localstack awslocal sqs list-queues --query 'QueueUrls' --output text | ForEach-Object { "     sqs:     $_" }
            Compose exec localstack awslocal sns list-topics --query 'Topics[].TopicArn' --output text | ForEach-Object { "     sns:     $_" }
            Capturar 'localstack-saude.png'

            Etapa 'Parte F - comprovantes gerados pela Lambda no S3 e no DynamoDB'
            $ok = Transferir 0 1 25 0
            $txOk = ($ok.Corpo | ConvertFrom-Json).txId
            $ab = Transferir 0 1 999999 0
            $txAb = ($ab.Corpo | ConvertFrom-Json).detail.txId
            Aviso '   ... aguardando a Lambda (a primeira execucao prepara o ambiente e demora)'
            for ($i = 0; $i -lt 90; $i++) {
                $n = Compose exec localstack awslocal dynamodb scan --table-name comprovantes --select COUNT --query Count --output text
                if ([int]($n | Select-Object -Last 1) -ge 2) { break }
                Start-Sleep -Seconds 2
            }
            Write-Host '   PS> docker compose exec localstack awslocal s3 ls s3://iceibank-comprovantes/comprovantes/'
            Compose exec localstack awslocal s3 ls s3://iceibank-comprovantes/comprovantes/ | ForEach-Object { "     $_" }
            Write-Host '   PS> docker compose exec localstack awslocal dynamodb scan --table-name comprovantes'
            Compose exec localstack awslocal dynamodb scan --table-name comprovantes --query 'Items[].[txId.S,resultado.S,valor.N,idOrigem.N,idDestino.N]' --output table | ForEach-Object { "     $_" }
            Titulo 'Logs da coordenadora:'
            Eventos @('agencia-2') 'NUVEM_' 2
            Capturar 'comprovante-s3-dynamo.png'

            Etapa 'Parte F - consulta do comprovante pela API (API Gateway -> Lambda consultar-comprovante)'
            Mostrar "GET $ApiComprovantes/$txOk" (Requisicao 'GET' "$ApiComprovantes/$txOk") 500
            Mostrar "GET $ApiComprovantes/$txAb" (Requisicao 'GET' "$ApiComprovantes/$txAb") 500
            Mostrar "GET $ApiComprovantes/nao-existe" (Requisicao 'GET' "$ApiComprovantes/nao-existe")
            Capturar 'api-comprovante.png'

            Etapa 'Parte F - a nuvem fora do caminho critico: transferencia com o LocalStack parado'
            Write-Host '   PS> docker compose stop localstack'
            Compose stop localstack | Out-Null
            $fora = Transferir 0 1 15 0
            $txFora = ($fora.Corpo | ConvertFrom-Json).txId
            Start-Sleep -Seconds 4
            Titulo 'Logs da coordenadora:'
            Eventos @('agencia-2') 'NUVEM_|2PC_CONCLUIDA' 3
            Capturar 'nuvem-fora-do-ar.png'

            Etapa 'Funcionalidade adicional (outbox): o comprovante aparece quando a nuvem volta'
            Write-Host '   PS> docker compose start localstack   (volta vazio; o init.sh recria os recursos)'
            Compose start localstack | Out-Null
            $r = $null
            for ($i = 0; $i -lt 90; $i++) {
                $r = Requisicao 'GET' "$ApiComprovantes/$txFora"
                if ($r.Status -eq 200) { break }
                Start-Sleep -Seconds 2
            }
            Eventos @('agencia-2') 'NUVEM_EVENTO_PUBLICADO' 2
            Mostrar "GET $ApiComprovantes/$txFora" $r 500
            Capturar 'outbox-comprovante.png'
        }
    }
} finally {
    Write-Host ''
}
