# Captura automatica das evidencias de BACKEND do Sprint 3 (Windows / PowerShell).
#
# Sobe as 3 agencias, executa o cenario pedido e tira o print da tela inteira, com
# a data (Get-Date) visivel. Deixe esta janela do PowerShell maximizada e nao mexa
# no computador enquanto ele roda. Os prints do app Flutter (app-*.png) sao feitos
# no emulador (ver app_mobile/README.md).
#
# Uso (dentro de iceibank\agencia, com o venv criado):
#   powershell -ExecutionPolicy Bypass -File .\capturar-evidencias-sprint3.ps1 eleicao
#   powershell -ExecutionPolicy Bypass -File .\capturar-evidencias-sprint3.ps1 failover
#   powershell -ExecutionPolicy Bypass -File .\capturar-evidencias-sprint3.ps1 historico
#   powershell -ExecutionPolicy Bypass -File .\capturar-evidencias-sprint3.ps1 conflito
#
# Requer RABBITMQ_URL em agencia\.env (ou na variavel de ambiente).

param(
    [Parameter(Mandatory = $true)][ValidateSet('eleicao', 'failover', 'historico', 'conflito')][string]$Cenario,
    # Para testar o script: nao pede Enter e grava os prints em outra pasta.
    [switch]$SemPausa,
    [string]$Destino
)

$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot

$Python = Join-Path $PSScriptRoot 'venv\Scripts\python.exe'
if (-not (Test-Path $Python)) { Write-Host "ERRO: crie o venv antes (python -m venv venv; .\venv\Scripts\pip install -r requirements.txt)"; exit 1 }
if (-not $env:RABBITMQ_URL -and -not (Test-Path '.env')) { Write-Host "ERRO: defina RABBITMQ_URL em agencia\.env"; exit 1 }

$Evid = if ($Destino) { $Destino } else { Join-Path $PSScriptRoot '..\evidencias\sprint3' }
$Logs = Join-Path $PSScriptRoot '.logs-execucao'
New-Item -ItemType Directory -Force $Evid, $Logs | Out-Null
$Offset = if ($env:OFFSET) { [int]$env:OFFSET } else { 0 }
# 127.0.0.1 e nao localhost: no Windows, localhost tenta o IPv6 primeiro e cada
# conexao nova demora ~2 s.
function Url($id) { "http://127.0.0.1:$(4000 + $Offset + $id)" }

$env:PYTHONUNBUFFERED = '1'
$env:PYTHONIOENCODING = 'utf-8'
[Console]::OutputEncoding = [Text.Encoding]::UTF8

function Titulo($texto) { Write-Host "`n$texto" -ForegroundColor Cyan }
function Aviso($texto) { Write-Host $texto -ForegroundColor Yellow }

function Etapa($texto) {
    Clear-Host
    Write-Host ('=' * 70) -ForegroundColor Blue
    Write-Host " ICEIBank - Sprint 3 | $texto" -ForegroundColor Blue
    Write-Host "   PS> Get-Date  ->  $(Get-Date)"
    Write-Host ('=' * 70) -ForegroundColor Blue
}

function Capturar($arquivo) {
    Start-Sleep -Milliseconds 1200
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    $tela = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
    $imagem = New-Object System.Drawing.Bitmap $tela.Width, $tela.Height
    $g = [System.Drawing.Graphics]::FromImage($imagem)
    $g.CopyFromScreen($tela.Location, [System.Drawing.Point]::Empty, $tela.Size)
    $destino = Join-Path $Evid $arquivo
    $imagem.Save($destino, [System.Drawing.Imaging.ImageFormat]::Png)
    $g.Dispose(); $imagem.Dispose()
    Write-Host ">> evidencia salva: evidencias\sprint3\$arquivo" -ForegroundColor Green
}

function Subir($id, $sufixo = '') {
    $env:AGENCIA_ID = "$id"
    $p = Start-Process $Python -ArgumentList '-m', 'src.main' -WindowStyle Hidden -PassThru `
        -RedirectStandardOutput "$Logs\agencia-$id$sufixo.log" -RedirectStandardError "$Logs\agencia-$id$sufixo.err"
    Set-Content "$Logs\agencia-$id.pid" $p.Id
}

function Derrubar($id) {
    $arquivo = "$Logs\agencia-$id.pid"
    if (Test-Path $arquivo) {
        Stop-Process -Id ([int](Get-Content $arquivo)) -Force -ErrorAction SilentlyContinue
        Remove-Item $arquivo
    }
}

function Esperar($id) {
    for ($i = 0; $i -lt 30; $i++) {
        try { Invoke-RestMethod "$(Url $id)/status" -TimeoutSec 1 | Out-Null; return } catch { Start-Sleep -Milliseconds 500 }
    }
    Write-Host "ERRO: Agencia $id nao subiu. Veja $Logs\agencia-$id.err"; exit 1
}

function ConsultarLideres([int[]]$ids) {
    foreach ($id in $ids) {
        $linha = "   PS> Invoke-RestMethod $(Url $id)/bully/lider  ->  "
        try { $linha += (Invoke-RestMethod "$(Url $id)/bully/lider" -TimeoutSec 2 | ConvertTo-Json -Compress) }
        catch { $linha += 'sem resposta (fora do ar)' }
        Write-Host $linha
    }
}

function EventosBully([string[]]$arquivos, [string]$padrao = 'ELEICAO_|TORNOU_LIDER|LIDER_ANUNCIADO|LIDER_NAO_RESPONDEU', [int]$ultimos = 40) {
    Get-Content $arquivos | Select-String -Pattern $padrao | Select-Object -Last $ultimos |
        ForEach-Object { '     ' + $_.Line.Substring(0, [Math]::Min(110, $_.Line.Length)) }
}

function SubirAsTres {
    # As 3 ao mesmo tempo, para provocar a "tempestade" de eleicoes da subida.
    foreach ($id in 0, 1, 2) { Subir $id }
    foreach ($id in 0, 1, 2) { Esperar $id }
    Start-Sleep -Seconds 3
}

function Preparar {
    Clear-Host
    Aviso 'As agencias que estiverem rodando (python -m src.main) serao encerradas.'
    Aviso 'Maximize esta janela e nao mexa no computador ate o fim.'
    if (-not $SemPausa) { Read-Host 'Enter para comecar (Ctrl+C para cancelar)' | Out-Null }
    Get-CimInstance Win32_Process -Filter "Name='python.exe'" |
        Where-Object { $_.CommandLine -like '*-m src.main*' } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    Start-Sleep -Seconds 1
    Remove-Item data\*.jsonl -ErrorAction SilentlyContinue
}

function Requisicao($metodo, $url, $corpo, $token, $cabecalhos = @{}) {
    # Devolve status e corpo mesmo em 4xx (o Invoke-RestMethod do PowerShell 5.1
    # lanca excecao e descarta o corpo).
    Add-Type -AssemblyName System.Net.Http
    $cliente = New-Object System.Net.Http.HttpClient
    $msg = New-Object System.Net.Http.HttpRequestMessage ([System.Net.Http.HttpMethod]::new($metodo)), $url
    if ($token) { $msg.Headers.Add('Authorization', "Bearer $token") }
    foreach ($k in $cabecalhos.Keys) { $msg.Headers.Add($k, $cabecalhos[$k]) }
    if ($corpo) { $msg.Content = New-Object System.Net.Http.StringContent (($corpo | ConvertTo-Json -Compress)), ([Text.Encoding]::UTF8), 'application/json' }
    $resposta = $cliente.SendAsync($msg).Result
    [pscustomobject]@{ Status = [int]$resposta.StatusCode; Corpo = $resposta.Content.ReadAsStringAsync().Result }
}

try {
    Preparar
    switch ($Cenario) {
        'eleicao' {
            SubirAsTres
            Etapa 'Parte A - eleicao inicial (Bully)'
            Write-Host 'As 3 agencias subiram juntas. Cada uma iniciou a propria eleicao.'
            Titulo '1) Quem cada agencia considera lider?'
            ConsultarLideres 0, 1, 2
            Titulo '2) Eventos de eleicao nos logs das agencias (a tempestade da subida)'
            EventosBully (Get-ChildItem "$Logs\agencia-?.log").FullName
            Aviso "`nAs 3 concordam: vence a agencia de maior id entre as ativas (2)."
            Capturar 'eleicao-inicial.png'
        }
        'failover' {
            SubirAsTres
            Etapa 'Parte B - failover automatico (heartbeat)'
            Titulo '1) Antes: as 3 no ar'
            ConsultarLideres 0, 1, 2
            Titulo "2) Derrubando a lider (Agencia 2, Stop-Process -Force) as $(Get-Date -Format HH:mm:ss)"
            Derrubar 2
            Write-Host '   aguardando o heartbeat (3s) + timeout (1s) + eleicao...'
            Start-Sleep -Seconds 6
            Titulo "3) Depois: consultando as agencias as $(Get-Date -Format HH:mm:ss)"
            ConsultarLideres 0, 1, 2
            Titulo '4) O que o heartbeat registrou nas agencias 0 e 1'
            foreach ($id in 0, 1) {
                Write-Host "   Agencia ${id}:"
                EventosBully "$Logs\agencia-$id.log" "LIDER_NAO_RESPONDEU|TORNOU_LIDER \{'idAgencia': 1\}|'liderId': 1," 3
            }
            Aviso "`nNinguem chamou nada a mao: a nova lider (1) foi eleita sozinha."
            Capturar 'failover.png'
        }
        'historico' {
            SubirAsTres
            Derrubar 2
            Start-Sleep -Seconds 6
            Subir 2 '-volta'
            Esperar 2
            Start-Sleep -Seconds 3
            Etapa 'Parte C - historico de liderancas'
            Write-Host 'Cenario: subida das 3 -> queda da Agencia 2 -> Agencia 2 volta.'
            Write-Host 'PS> python historico_lideranca.py'
            & $Python historico_lideranca.py | Select-Object -Last 32
            Capturar 'historico-lideranca.png'
        }
        'conflito' {
            SubirAsTres
            $A0 = Url 0
            $TA = (Invoke-RestMethod -Method Post "$A0/auth/login" -ContentType 'application/json' -Body '{"usuario":"ana","senha":"senha123"}').access_token
            Requisicao 'POST' "$A0/contas" @{ id = 0; nomeAluno = 'Ana'; saldoInicial = 100 } $TA | Out-Null

            Etapa 'Parte E - sincronizacao offline-first com deteccao de conflito'
            Titulo '1) App le a conta 0 e guarda o vetorAtual'
            $leitura = Requisicao 'GET' "$A0/contas/0" $null $TA
            Write-Host "   GET /contas/0 -> $($leitura.Corpo)"
            $vetor = ($leitura.Corpo | ConvertFrom-Json).vetorAtual

            Titulo '2) Enquanto o app esta offline, um deposito de R$25 chega por outro caminho'
            $dep = Requisicao 'POST' "$A0/contas/0/depositar" @{ valor = 25 } $TA
            Write-Host "   [HTTP $($dep.Status)] $($dep.Corpo)"

            Titulo "3) App sincroniza um saque de R`$10 com o vetor antigo [$($vetor -join ', ')]"
            $r = Requisicao 'POST' "$A0/contas/0/sincronizar" @{ tipo = 'SAQUE'; valor = 10; vetorConhecido = $vetor } $TA @{ 'Idempotency-Key' = 'demo-1' }
            Write-Host "   [HTTP $($r.Status)]"
            ($r.Corpo | ConvertFrom-Json | ConvertTo-Json -Depth 5) -split "`n" | ForEach-Object { "   $_" } | Write-Host
            $novo = ($r.Corpo | ConvertFrom-Json).detail.vetorAtual

            Titulo "4) Nova tentativa com o vetorAtual devolvido no conflito [$($novo -join ', ')]"
            $r2 = Requisicao 'POST' "$A0/contas/0/sincronizar" @{ tipo = 'SAQUE'; valor = 10; vetorConhecido = $novo } $TA @{ 'Idempotency-Key' = 'demo-2' }
            Write-Host "   [HTTP $($r2.Status)] $($r2.Corpo)"
            Capturar 'conflito-sincronizacao.png'
        }
    }
    Write-Host "`nConcluido. As agencias abertas por este script serao encerradas agora." -ForegroundColor Green
}
finally {
    foreach ($id in 0, 1, 2) { Derrubar $id }
}
