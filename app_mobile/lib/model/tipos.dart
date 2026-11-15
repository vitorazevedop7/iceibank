import 'dart:convert';

import '../config.dart';

/// Erro vindo da API (ou da falta dela). `status == 0` significa que nao houve
/// resposta: agencia fora do ar, sem rede ou timeout.
class ErroApi implements Exception {
  ErroApi(this.status, this.mensagem, {this.detalhe, this.tokenExpirado = false});

  final int status;
  final String mensagem;

  /// Corpo `detail` da resposta de erro (no 409 de sincronizacao traz
  /// contaAtual e vetorAtual).
  final Map<String, dynamic>? detalhe;
  final bool tokenExpirado;

  bool get semConexao => status == 0;

  @override
  String toString() => mensagem;
}

List<int> _vetor(dynamic valor) =>
    (valor as List<dynamic>? ?? const []).map((e) => (e as num).toInt()).toList();

class Conta {
  Conta({
    required this.id,
    required this.nomeAluno,
    required this.saldo,
    required this.vetorAtual,
    required this.atualizadaEm,
  });

  final int id;
  final String nomeAluno;

  /// Ultimo saldo CONFIRMADO pela agencia (nunca inclui operacoes pendentes).
  final double saldo;

  /// Vetor da agencia no momento da leitura deste saldo. E ele que vai junto de
  /// uma operacao feita offline, para a agencia detectar conflito.
  final List<int> vetorAtual;
  final DateTime atualizadaEm;

  factory Conta.daApi(Map<String, dynamic> json, {List<int>? vetor}) => Conta(
        id: (json['id'] as num).toInt(),
        nomeAluno: json['nomeAluno'] as String? ?? '',
        saldo: (json['saldo'] as num).toDouble(),
        vetorAtual: vetor ?? _vetor(json['vetorAtual']),
        atualizadaEm: DateTime.now(),
      );

  Map<String, Object?> paraBanco(String usuario) => {
        'usuario': usuario,
        'id': id,
        'nome': nomeAluno,
        'saldo': saldo,
        'vetor': jsonEncode(vetorAtual),
        'atualizada_em': atualizadaEm.toIso8601String(),
      };

  factory Conta.doBanco(Map<String, Object?> linha) => Conta(
        id: linha['id'] as int,
        nomeAluno: linha['nome'] as String,
        saldo: (linha['saldo'] as num).toDouble(),
        vetorAtual: _vetor(jsonDecode(linha['vetor'] as String)),
        atualizadaEm: DateTime.parse(linha['atualizada_em'] as String),
      );
}

enum TipoOperacao {
  deposito('DEPOSITO', 'Deposito'),
  saque('SAQUE', 'Saque'),
  transferencia('TRANSFERENCIA', 'Transferencia');

  const TipoOperacao(this.api, this.rotulo);
  final String api;
  final String rotulo;

  static TipoOperacao daApi(String valor) =>
      TipoOperacao.values.firstWhere((t) => t.api == valor);
}

enum EstadoPendente {
  /// Na fila, esperando conexao com a agencia.
  pendente,

  /// A agencia recusou com 409: a conta mudou enquanto o app estava offline.
  /// Fica parada ate a pessoa decidir (reaplicar ou descartar).
  conflito,

  /// A agencia recusou por regra de negocio (saldo insuficiente, conta nao
  /// encontrada...). Nao adianta tentar de novo.
  rejeitada,
}

/// Operacao feita sem conexao com a agencia responsavel, guardada no SQLite.
class OperacaoPendente {
  OperacaoPendente({
    this.id,
    required this.chave,
    required this.usuario,
    required this.idConta,
    required this.tipo,
    required this.valor,
    this.idDestino,
    required this.vetorConhecido,
    this.estado = EstadoPendente.pendente,
    this.mensagem,
    this.saldoReal,
    this.vetorConflito,
    required this.criadaEm,
  });

  final int? id;

  /// Idempotency-Key: se a resposta da sincronizacao se perder, o reenvio nao
  /// aplica a operacao duas vezes.
  final String chave;
  final String usuario;
  final int idConta;
  final TipoOperacao tipo;
  final double valor;
  final int? idDestino;
  List<int> vetorConhecido;
  EstadoPendente estado;
  String? mensagem;

  /// Preenchidos no conflito: o estado REAL da conta devolvido pela agencia.
  double? saldoReal;
  List<int>? vetorConflito;
  final DateTime criadaEm;

  int get agencia => ConfigAgencias.agenciaResponsavel(idConta);

  /// Efeito esperado no saldo da conta de origem (UI otimista).
  double get efeitoNoSaldo => tipo == TipoOperacao.deposito ? valor : -valor;

  String get descricao {
    switch (tipo) {
      case TipoOperacao.deposito:
        return 'Deposito na conta $idConta';
      case TipoOperacao.saque:
        return 'Saque da conta $idConta';
      case TipoOperacao.transferencia:
        return 'Transferencia $idConta -> $idDestino';
    }
  }

  Map<String, Object?> paraBanco() => {
        if (id != null) 'id': id,
        'chave': chave,
        'usuario': usuario,
        'id_conta': idConta,
        'tipo': tipo.api,
        'valor': valor,
        'id_destino': idDestino,
        'vetor': jsonEncode(vetorConhecido),
        'estado': estado.name,
        'mensagem': mensagem,
        'saldo_real': saldoReal,
        'vetor_conflito': vetorConflito == null ? null : jsonEncode(vetorConflito),
        'criada_em': criadaEm.toIso8601String(),
      };

  factory OperacaoPendente.doBanco(Map<String, Object?> linha) => OperacaoPendente(
        id: linha['id'] as int,
        chave: linha['chave'] as String,
        usuario: linha['usuario'] as String,
        idConta: linha['id_conta'] as int,
        tipo: TipoOperacao.daApi(linha['tipo'] as String),
        valor: (linha['valor'] as num).toDouble(),
        idDestino: linha['id_destino'] as int?,
        vetorConhecido: _vetor(jsonDecode(linha['vetor'] as String)),
        estado: EstadoPendente.values.byName(linha['estado'] as String),
        mensagem: linha['mensagem'] as String?,
        saldoReal: (linha['saldo_real'] as num?)?.toDouble(),
        vetorConflito: linha['vetor_conflito'] == null
            ? null
            : _vetor(jsonDecode(linha['vetor_conflito'] as String)),
        criadaEm: DateTime.parse(linha['criada_em'] as String),
      );

  Map<String, Object?> paraApi() => {
        'tipo': tipo.api,
        'valor': valor,
        'vetorConhecido': vetorConhecido,
        if (idDestino != null) 'idDestino': idDestino,
      };
}

/// Formata um valor em reais sem depender do pacote intl: 1234.5 -> "R$ 1.234,50".
String reais(double valor) {
  final negativo = valor < 0;
  final centavos = (valor.abs() * 100).round();
  final inteiro = (centavos ~/ 100).toString();
  final resto = (centavos % 100).toString().padLeft(2, '0');
  final milhares = StringBuffer();
  for (var i = 0; i < inteiro.length; i++) {
    if (i > 0 && (inteiro.length - i) % 3 == 0) milhares.write('.');
    milhares.write(inteiro[i]);
  }
  return '${negativo ? '-' : ''}R\$ $milhares,$resto';
}

String vetorTexto(List<int> vetor) => '[${vetor.join(', ')}]';

String horaCurta(DateTime t) =>
    '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}:'
    '${t.second.toString().padLeft(2, '0')}';
