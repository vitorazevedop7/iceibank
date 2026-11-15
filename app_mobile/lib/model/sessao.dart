import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Dados da sessao guardados no aparelho. O JWT vai para o armazenamento seguro
/// (Keystore/Keychain), nao para um arquivo comum: e a credencial de um banco.
///
/// O endereco das agencias tambem fica salvo, para o app reabrir offline ja
/// sabendo com quem falar quando a rede voltar.
class SessaoArmazenada {
  SessaoArmazenada({
    required this.token,
    required this.usuario,
    required this.contas,
    required this.expiraEm,
    required this.host,
    required this.offset,
  });

  final String token;
  final String usuario;
  final List<int> contas;
  final DateTime expiraEm;
  final String host;
  final int offset;

  bool get expirada => DateTime.now().isAfter(expiraEm);

  /// Le as claims do JWT sem validar a assinatura (quem valida e a agencia; o app
  /// so precisa saber quais contas mostrar e quando o token vence).
  static ({String usuario, List<int> contas, DateTime expiraEm}) lerClaims(String token) {
    final partes = token.split('.');
    if (partes.length != 3) throw const FormatException('JWT malformado');
    final payload =
        jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(partes[1]))))
            as Map<String, dynamic>;
    return (
      usuario: payload['sub'] as String,
      contas: (payload['contas'] as List<dynamic>).map((e) => (e as num).toInt()).toList(),
      expiraEm: DateTime.fromMillisecondsSinceEpoch((payload['exp'] as num).toInt() * 1000),
    );
  }
}

class ArmazenamentoSessao {
  static const _armazenamento = FlutterSecureStorage();

  Future<void> salvar(String token, String host, int offset) async {
    await _armazenamento.write(key: 'token', value: token);
    await _armazenamento.write(key: 'host', value: host);
    await _armazenamento.write(key: 'offset', value: '$offset');
  }

  Future<SessaoArmazenada?> carregar() async {
    final token = await _armazenamento.read(key: 'token');
    if (token == null) return null;
    try {
      final claims = SessaoArmazenada.lerClaims(token);
      return SessaoArmazenada(
        token: token,
        usuario: claims.usuario,
        contas: claims.contas,
        expiraEm: claims.expiraEm,
        host: await _armazenamento.read(key: 'host') ?? 'localhost',
        offset: int.tryParse(await _armazenamento.read(key: 'offset') ?? '') ?? 0,
      );
    } on FormatException {
      await limparToken();
      return null;
    }
  }

  Future<({String? host, int offset})> ultimoEndereco() async => (
        host: await _armazenamento.read(key: 'host'),
        offset: int.tryParse(await _armazenamento.read(key: 'offset') ?? '') ?? 0,
      );

  /// Logout: apaga so o token. O endereco fica, para facilitar o proximo login.
  Future<void> limparToken() => _armazenamento.delete(key: 'token');
}
