import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:iceibank_app/controller/sessao_controller.dart';
import 'package:iceibank_app/model/api_cliente.dart';
import 'package:iceibank_app/model/sessao.dart';
import 'package:iceibank_app/model/tipos.dart';
import 'package:iceibank_app/view/login_view.dart';

String _jwtFalso(Map<String, dynamic> payload) {
  String parte(Map<String, dynamic> m) =>
      base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');
  return '${parte({'alg': 'HS256'})}.${parte(payload)}.assinatura';
}

void main() {
  test('reais formata no padrao brasileiro', () {
    expect(reais(0), 'R\$ 0,00');
    expect(reais(1234.5), 'R\$ 1.234,50');
    expect(reais(1000000), 'R\$ 1.000.000,00');
    expect(reais(-10.257), '-R\$ 10,26');
  });

  test('claims do JWT: usuario, contas e expiracao', () {
    final token = _jwtFalso({'sub': 'ana', 'contas': [0, 3], 'exp': 2000000000});
    final claims = SessaoArmazenada.lerClaims(token);
    expect(claims.usuario, 'ana');
    expect(claims.contas, [0, 3]);
    expect(claims.expiraEm, DateTime.fromMillisecondsSinceEpoch(2000000000 * 1000));
  });

  test('operacao pendente sobrevive ida e volta ao SQLite', () {
    final op = OperacaoPendente(
      id: 7,
      chave: 'abc',
      usuario: 'ana',
      idConta: 3,
      tipo: TipoOperacao.transferencia,
      valor: 25,
      idDestino: 1,
      vetorConhecido: [4, 1, 0],
      estado: EstadoPendente.conflito,
      saldoReal: 80,
      vetorConflito: [6, 1, 0],
      criadaEm: DateTime(2026, 11, 15, 10),
    );
    final volta = OperacaoPendente.doBanco(op.paraBanco());
    expect(volta.vetorConhecido, [4, 1, 0]);
    expect(volta.vetorConflito, [6, 1, 0]);
    expect(volta.estado, EstadoPendente.conflito);
    expect(volta.agencia, 0);
    expect(volta.efeitoNoSaldo, -25);
    expect(volta.paraApi(), {
      'tipo': 'TRANSFERENCIA',
      'valor': 25.0,
      'vetorConhecido': [4, 1, 0],
      'idDestino': 1,
    });
  });

  testWidgets('tela de login mostra campos e usuarios de teste', (tester) async {
    final sessao = SessaoController(ApiCliente())..carregando = false;
    await tester.pumpWidget(MaterialApp(home: LoginView(sessao: sessao)));
    expect(find.text('ICEIBank'), findsOneWidget);
    expect(find.text('Entrar'), findsOneWidget);
    expect(find.textContaining('senha123'), findsOneWidget);
  });
}
