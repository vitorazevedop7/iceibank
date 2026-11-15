import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../config.dart';
import 'tipos.dart';

/// Camada MODEL - cliente HTTP das agencias. Mesmo papel do `api.ts` do frontend
/// web: todo acesso a rede passa por `_requisicao`, que
///   1. anexa o JWT da sessao;
///   2. traduz o corpo de erro da API (`detail.erro`) numa mensagem exibivel;
///   3. marca o 401 por token expirado;
///   4. (novo no mobile) transforma falta de rede/timeout em ErroApi(status 0),
///      que e o sinal para o modo offline enfileirar a operacao.
class ApiCliente {
  ApiCliente({http.Client? cliente}) : _http = cliente ?? http.Client();

  final http.Client _http;
  ConfigAgencias config = ConfigAgencias(host: ConfigAgencias.hostPadrao());
  String? token;

  Future<Map<String, dynamic>> _requisicao(
    int agencia,
    String caminho, {
    String metodo = 'GET',
    Object? corpo,
    Map<String, String> cabecalhos = const {},
    Duration limite = Intervalos.timeoutOperacao,
  }) async {
    final uri = Uri.parse('${config.url(agencia)}$caminho');
    final headers = {
      'Content-Type': 'application/json',
      if (token != null) 'Authorization': 'Bearer $token',
      ...cabecalhos,
    };

    final http.Response resposta;
    try {
      final futura = metodo == 'GET'
          ? _http.get(uri, headers: headers)
          : _http.post(uri, headers: headers, body: corpo == null ? null : jsonEncode(corpo));
      resposta = await futura.timeout(limite);
    } on TimeoutException {
      throw ErroApi(0, 'A Agencia $agencia nao respondeu a tempo.');
    } on SocketException {
      throw ErroApi(0, 'Sem conexao com a Agencia $agencia (${config.url(agencia)}).');
    } on http.ClientException {
      throw ErroApi(0, 'Sem conexao com a Agencia $agencia (${config.url(agencia)}).');
    }

    dynamic dados;
    try {
      dados = resposta.bodyBytes.isEmpty ? <String, dynamic>{} : jsonDecode(utf8.decode(resposta.bodyBytes));
    } on FormatException {
      dados = <String, dynamic>{};
    }

    if (resposta.statusCode >= 200 && resposta.statusCode < 300) {
      return dados is Map<String, dynamic> ? dados : {'dados': dados};
    }

    final detail = dados is Map ? dados['detail'] : null;
    Map<String, dynamic>? detalhe;
    String mensagem;
    if (detail is Map) {
      detalhe = Map<String, dynamic>.from(detail);
      mensagem = '${detail['erro'] ?? 'Erro ${resposta.statusCode} na Agencia $agencia.'}';
    } else if (detail is String) {
      mensagem = detail;
    } else if (detail is List) {
      // 422 do FastAPI: lista de erros de validacao.
      mensagem = 'Dados invalidos: ${detail.map((e) => e is Map ? e['msg'] : e).join('; ')}';
    } else {
      mensagem = 'Erro ${resposta.statusCode} na Agencia $agencia.';
    }
    throw ErroApi(
      resposta.statusCode,
      mensagem,
      detalhe: detalhe,
      tokenExpirado: resposta.statusCode == 401 && mensagem.toLowerCase().contains('expirado'),
    );
  }

  Future<Map<String, dynamic>> login(int agencia, String usuario, String senha) =>
      _requisicao(agencia, '/auth/login',
          metodo: 'POST', corpo: {'usuario': usuario, 'senha': senha});

  Future<Conta> consultarConta(int idConta) async => Conta.daApi(
      await _requisicao(ConfigAgencias.agenciaResponsavel(idConta), '/contas/$idConta'));

  Future<void> criarConta(int idConta, String nome, double saldoInicial) => _requisicao(
        ConfigAgencias.agenciaResponsavel(idConta),
        '/contas',
        metodo: 'POST',
        corpo: {'id': idConta, 'nomeAluno': nome, 'saldoInicial': saldoInicial},
      );

  Future<Map<String, dynamic>> depositar(int idConta, double valor) => _requisicao(
        ConfigAgencias.agenciaResponsavel(idConta),
        '/contas/$idConta/depositar',
        metodo: 'POST',
        corpo: {'valor': valor},
      );

  Future<Map<String, dynamic>> sacar(int idConta, double valor) => _requisicao(
        ConfigAgencias.agenciaResponsavel(idConta),
        '/contas/$idConta/sacar',
        metodo: 'POST',
        corpo: {'valor': valor},
      );

  /// Transferencia online. A chave de idempotencia (funcionalidade adicional do
  /// Sprint 1) evita debito duplo se a pessoa tocar duas vezes ou a resposta se
  /// perder.
  Future<Map<String, dynamic>> transferir(
          int idOrigem, int idDestino, double valor, String chave) =>
      _requisicao(
        ConfigAgencias.agenciaResponsavel(idOrigem),
        '/transferencias',
        metodo: 'POST',
        corpo: {'idOrigem': idOrigem, 'idDestino': idDestino, 'valor': valor},
        cabecalhos: {'Idempotency-Key': chave},
      );

  /// Sprint 3, Parte E: envia uma operacao feita offline junto do vetor conhecido.
  Future<Map<String, dynamic>> sincronizar(OperacaoPendente op) => _requisicao(
        op.agencia,
        '/contas/${op.idConta}/sincronizar',
        metodo: 'POST',
        corpo: op.paraApi(),
        cabecalhos: {'Idempotency-Key': op.chave},
      );

  /// GET /bully/lider (publica). Timeout curto: o painel nao pode travar.
  Future<int?> lider(int agencia) async {
    final dados = await _requisicao(agencia, '/bully/lider',
        limite: Intervalos.timeoutLideranca);
    return (dados['liderAtual'] as num?)?.toInt();
  }
}
