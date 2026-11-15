import 'dart:io' show Platform;

/// Onde estao as 3 agencias. Mesma convencao do backend (config.py) e do
/// frontend web (api.ts): porta base 4000 + OFFSET, uma porta por agencia.
class ConfigAgencias {
  const ConfigAgencias({required this.host, this.offset = 0});

  /// Endereco da maquina que roda as agencias, visto pelo celular.
  /// No emulador Android, o "localhost" do computador e 10.0.2.2.
  final String host;
  final int offset;

  static const int numeroAgencias = 3;
  static const List<int> ids = [0, 1, 2];

  String url(int idAgencia) => 'http://$host:${4000 + offset + idAgencia}';

  /// Mesma regra de particao do backend: a conta pertence a agencia id % 3.
  static int agenciaResponsavel(int idConta) => idConta % numeroAgencias;

  static String hostPadrao() {
    try {
      return Platform.isAndroid ? '10.0.2.2' : 'localhost';
    } catch (_) {
      return 'localhost';
    }
  }
}

/// Intervalos do app (ver RESPOSTAS.md, Sprint 3, Parte D, pergunta 1).
class Intervalos {
  /// Consulta de /bully/lider. Igual ao heartbeat das agencias: consultar mais
  /// rapido que isso nao mostraria a troca antes, porque as proprias agencias so
  /// percebem a queda da lider no proximo heartbeat.
  static const Duration lideranca = Duration(seconds: 3);

  /// Timeout da consulta de lideranca: curto, para o painel nao travar numa agencia
  /// fora do ar.
  static const Duration timeoutLideranca = Duration(milliseconds: 1500);

  /// Timeout das operacoes bancarias. Passou disso, a operacao vai para a fila.
  static const Duration timeoutOperacao = Duration(seconds: 4);

  /// Nova tentativa de sincronizar a fila mesmo sem evento de conectividade (cobre
  /// o caso "wi-fi ligado, mas a agencia estava fora do ar").
  static const Duration retentativaFila = Duration(seconds: 10);
}
