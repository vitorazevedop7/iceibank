# ICEIBank - app mobile (Flutter)

Cliente mobile do ICEIBank (Sprint 3). Consome a mesma API REST das agencias que o
frontend web usa, mais:

- **painel de lideranca**: qual agencia e a lider eleita pelo Bully, atualizado a cada 3 s
  sem a pessoa tocar na tela, com o indicador de agencias ativas;
- **offline-first**: saldo em cache (SQLite), fila de operacoes pendentes, saldo provisorio
  (UI otimista) e sincronizacao automatica quando a conexao volta, com tratamento visivel
  do conflito (HTTP 409).

## Estrutura (MVC, como o frontend web)

```
lib/
├── main.dart                     # MaterialApp: login ou painel, conforme a sessao
├── config.dart                   # host/portas das agencias, particao, intervalos
├── model/
│   ├── api_cliente.dart          # HTTP + traducao de erros (status 0 = sem conexao)
│   ├── banco_local.dart          # SQLite: cache de contas e fila de pendentes
│   ├── sessao.dart               # JWT no armazenamento seguro + leitura das claims
│   └── tipos.dart                # Conta, OperacaoPendente, ErroApi
├── controller/
│   ├── sessao_controller.dart    # login (tenta as 3 agencias), logout, expiracao
│   ├── banco_controller.dart     # saldo, operacoes, fila offline e sincronizacao
│   └── lideranca_controller.dart # polling de /bully/lider com fallback
└── view/
    ├── login_view.dart
    ├── painel_view.dart          # contas, formulario, fila e dialogo de conflito
    └── painel_lideranca.dart     # lider atual, agencias ativas, trocas observadas
```

## Como rodar

Pre-requisitos: Flutter SDK (`flutter doctor` sem erros criticos) e um emulador Android
ou celular com depuracao USB. As 3 agencias precisam estar no ar (ver README da raiz).

1. Gere as pastas de plataforma (elas nao vao para o Git; so o codigo Dart vai):

   ```bash
   cd app_mobile
   flutter create --org br.pucminas --project-name iceibank_app --platforms=android,ios .
   ```

   O `flutter create .` nao sobrescreve `lib/`, `test/` nem o `pubspec.yaml`.

2. **Android: libere HTTP sem TLS.** As agencias falam `http://`, que o Android bloqueia por
   padrao desde a versao 9. Em `android/app/src/main/AndroidManifest.xml`, acrescente a
   permissao de internet e o atributo `usesCleartextTraffic` na tag `<application>`:

   ```xml
   <manifest xmlns:android="http://schemas.android.com/apk/res/android">
       <uses-permission android:name="android.permission.INTERNET"/>
       <application
           android:usesCleartextTraffic="true"
           android:label="iceibank_app"
           ...>
   ```

   (Sem isso o app abre, mas toda chamada falha como "sem conexao".)

3. Instale as dependencias e rode:

   ```bash
   flutter pub get
   flutter test
   flutter run
   ```

4. Na tela de login, abra "Servidor" e confira o endereco:
   - **emulador Android:** `10.0.2.2` (e o localhost do computador visto de dentro do emulador);
   - **simulador iOS:** `localhost`;
   - **celular fisico:** o IP do computador na rede local (ex.: `192.168.0.10`). As
     agencias ja escutam em `0.0.0.0`; libere as portas 4000-4002 no firewall se preciso.

   Se usar `OFFSET` nas agencias, informe o mesmo valor no app.

Usuarios de teste: `ana`, `bruno`, `carla`, senha `senha123`. As contas vivem em memoria nas
agencias: se a conta aparecer como "nao encontrada", toque em **Abrir conta**.

## Roteiro para os prints

| Print | Como reproduzir |
|-------|-----------------|
| `app-lider-atual.png` | 3 agencias no ar, app logado: painel mostra "Agencia 2" e as 3 agencias verdes |
| `app-failover.png` | com o app aberto, derrube a Agencia 2 (Ctrl+C no terminal dela). Sem tocar no app, em ~4-7 s o painel passa por "nao responde" e mostra "Agencia 1"; a lista "Trocas observadas" registra `2 -> 1` |
| `app-offline.png` | consulte o saldo, ligue o modo aviao, faca um deposito: banner de modo offline, saldo provisorio em italico e o item "Pendente" na fila |
| `app-sincronizacao.png` | desligue o modo aviao e nao toque em nada: o banner "Sincronizando...", a SnackBar "Deposito ... sincronizado" e a fila vazia |
| conflito (tarefa 10.2.5) | modo aviao, saque pelo app; pelo frontend web ou `curl`, deposite na mesma conta; desligue o modo aviao: o app mostra o dialogo "Conflito na sincronizacao" com o saldo real |

Dica para o modo aviao no emulador: puxe a barra de notificacoes e ative "Modo aviao", ou use
`adb shell cmd connectivity airplane-mode enable` / `disable`.
