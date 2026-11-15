import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import '../config.dart';
import '../model/api_cliente.dart';
import '../model/banco_local.dart';
import '../model/tipos.dart';
import 'sessao_controller.dart';

/// Mensagem para a view mostrar (SnackBar, ou dialogo no caso de conflito).
class Aviso {
  const Aviso(this.texto, {this.erro = false, this.conflito});
  final String texto;
  final bool erro;
  final OperacaoPendente? conflito;
}

typedef ResultadoOperacao = ({String mensagem, bool pendente});

/// Controller do fluxo bancario, offline-first.
///
/// Regra geral: a tela sempre le do cache local (SQLite), e a rede so atualiza o
/// cache. Uma escrita tenta a agencia primeiro; se nao houver conexao com a agencia
/// responsavel, ela vira uma operacao pendente na fila, com o vetor que o app
/// conhecia da conta. A fila e sincronizada sozinha quando a conectividade volta
/// (connectivity_plus) e, como reforco, a cada poucos segundos enquanto houver
/// pendencia (cobre "rede ok, mas a agencia estava fora do ar").
class BancoController extends ChangeNotifier {
  BancoController({
    required this.api,
    required this.sessao,
    BancoLocal? banco,
    Connectivity? conectividade,
  })  : _banco = banco ?? BancoLocal(),
        _conectividade = conectividade ?? Connectivity();

  final ApiCliente api;
  final SessaoController sessao;
  final BancoLocal _banco;
  final Connectivity _conectividade;
  final _uuid = const Uuid();
  final _avisos = StreamController<Aviso>.broadcast();

  Stream<Aviso> get avisos => _avisos.stream;

  /// Ultimo estado CONFIRMADO de cada conta (vem do cache e da API).
  Map<int, Conta> contas = {};

  /// Contas que a agencia nao reconhece (ex.: 404 apos a agencia reiniciar).
  Map<int, String> problemasConta = {};

  /// Fila local, em ordem de criacao: pendentes, conflitos e rejeitadas.
  List<OperacaoPendente> fila = [];

  bool redeDisponivel = true;
  Set<int> agenciasInalcancaveis = {};
  bool sincronizando = false;

  StreamSubscription<List<ConnectivityResult>>? _assinatura;
  Timer? _timer;
  bool _descartado = false;

  String get _usuario => sessao.usuario;

  List<OperacaoPendente> get pendentes =>
      fila.where((o) => o.estado == EstadoPendente.pendente).toList();

  // --- ciclo de vida -------------------------------------------------------------

  Future<void> iniciar() async {
    final salvas = await _banco.contas(_usuario);
    contas = {for (final c in salvas) if (sessao.contas.contains(c.id)) c.id: c};
    fila = await _banco.pendentes(_usuario);
    _notificar();

    redeDisponivel = _temRede(await _conectividade.checkConnectivity());
    _assinatura = _conectividade.onConnectivityChanged.listen(_aoMudarConectividade);
    _timer = Timer.periodic(Intervalos.retentativaFila, (_) {
      if (redeDisponivel && pendentes.isNotEmpty) sincronizar();
    });
    _notificar();

    if (redeDisponivel) {
      await sincronizar();
      await atualizarTudo();
    }
  }

  bool _temRede(List<ConnectivityResult> resultados) =>
      resultados.any((r) => r != ConnectivityResult.none);

  Future<void> _aoMudarConectividade(List<ConnectivityResult> resultados) async {
    final agora = _temRede(resultados);
    if (agora == redeDisponivel) return;
    redeDisponivel = agora;
    _notificar();
    if (!agora) return;

    // Voltou a conexao: sincroniza a fila sem a pessoa tocar em nada. A pequena
    // espera da tempo de a interface de rede ficar utilizavel de fato (logo depois
    // de sair do modo aviao o DNS/rota ainda podem falhar).
    if (pendentes.isNotEmpty) {
      _avisar('Conexao restabelecida. Sincronizando ${pendentes.length} operacao(oes) pendente(s)...');
    }
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    await sincronizar();
    await atualizarTudo();
  }

  // --- leitura ------------------------------------------------------------------------

  Future<void> atualizarTudo() async {
    await Future.wait(sessao.contas.map(atualizarConta));
  }

  Future<void> atualizarConta(int idConta) async {
    if (_descartado) return;
    final agencia = ConfigAgencias.agenciaResponsavel(idConta);
    try {
      final conta = await api.consultarConta(idConta);
      if (_descartado) return;
      contas[idConta] = conta;
      problemasConta.remove(idConta);
      agenciasInalcancaveis.remove(agencia);
      await _banco.salvarConta(_usuario, conta);
    } on ErroApi catch (erro) {
      if (_descartado) return;
      if (erro.semConexao) {
        // Sem conexao: a tela continua com o ultimo dado conhecido (cache).
        agenciasInalcancaveis.add(agencia);
      } else if (erro.status == 401) {
        await _sessaoExpirada(erro);
        return;
      } else if (erro.status == 404) {
        // A agencia nao tem a conta (estado em memoria: ela pode ter reiniciado).
        // O cache estaria mentindo, entao sai da tela.
        problemasConta[idConta] = erro.mensagem;
        contas.remove(idConta);
        await _banco.removerConta(_usuario, idConta);
      } else {
        problemasConta[idConta] = erro.mensagem;
      }
    }
    _notificar();
  }

  /// UI otimista: saldo confirmado + efeito das operacoes ainda na fila.
  double saldoProvisorio(int idConta) {
    final confirmado = contas[idConta]?.saldo ?? 0;
    return pendentes
        .where((o) => o.idConta == idConta)
        .fold(confirmado, (saldo, o) => saldo + o.efeitoNoSaldo);
  }

  bool temPendencia(int idConta) => fila.any((o) => o.idConta == idConta);

  // --- escrita ------------------------------------------------------------------------

  Future<void> abrirConta(int idConta, double saldoInicial) async {
    final nome = _usuario[0].toUpperCase() + _usuario.substring(1);
    await _executarOnline(() => api.criarConta(idConta, nome, saldoInicial));
    await atualizarConta(idConta);
  }

  /// Deposito, saque ou transferencia. Online: chama a API normal. Sem conexao com
  /// a agencia responsavel: guarda na fila e devolve `pendente: true`.
  /// Erros de negocio (saldo insuficiente, conta nao encontrada, 403...) sobem como
  /// ErroApi para a view mostrar.
  Future<ResultadoOperacao> executar(TipoOperacao tipo, int idConta, double valor,
      {int? idDestino}) async {
    final agencia = ConfigAgencias.agenciaResponsavel(idConta);
    if (!redeDisponivel) {
      return _enfileirar(tipo, idConta, valor, idDestino);
    }
    try {
      final String mensagem;
      switch (tipo) {
        case TipoOperacao.deposito:
          await _executarOnline(() => api.depositar(idConta, valor));
          mensagem = 'Deposito de ${reais(valor)} na conta $idConta concluido.';
        case TipoOperacao.saque:
          await _executarOnline(() => api.sacar(idConta, valor));
          mensagem = 'Saque de ${reais(valor)} da conta $idConta concluido.';
        case TipoOperacao.transferencia:
          final resposta = await _executarOnline(
              () => api.transferir(idConta, idDestino!, valor, _uuid.v4()));
          mensagem = '${resposta['mensagem'] ?? 'Transferencia concluida.'}';
      }
      // Rele a conta: o saldo e, principalmente, o vetor novo. Sem isso, a proxima
      // operacao offline iria com um vetor velho e daria conflito com a propria
      // operacao que acabou de ser feita.
      await atualizarConta(idConta);
      if (idDestino != null && sessao.contas.contains(idDestino)) {
        await atualizarConta(idDestino);
      }
      return (mensagem: mensagem, pendente: false);
    } on ErroApi catch (erro) {
      if (!erro.semConexao) rethrow;
      agenciasInalcancaveis.add(agencia);
      // Timeout e um caso ambiguo: a agencia pode ter aplicado a operacao e so a
      // resposta se perdeu. Mesmo assim e seguro enfileirar - se ela aplicou, o
      // vetor da agencia avancou e a sincronizacao vai dar 409, sem aplicar duas
      // vezes.
      return _enfileirar(tipo, idConta, valor, idDestino);
    }
  }

  Future<Map<String, dynamic>> _executarOnline(
      Future<Object?> Function() chamada) async {
    try {
      final resultado = await chamada();
      return resultado is Map<String, dynamic> ? resultado : {};
    } on ErroApi catch (erro) {
      if (erro.status == 401) await _sessaoExpirada(erro);
      rethrow;
    }
  }

  Future<ResultadoOperacao> _enfileirar(
      TipoOperacao tipo, int idConta, double valor, int? idDestino) async {
    final agencia = ConfigAgencias.agenciaResponsavel(idConta);
    final conta = contas[idConta];
    if (conta == null) {
      throw ErroApi(0,
          'Sem conexao com a Agencia $agencia e sem dados salvos da conta $idConta: '
          'nao da para registrar a operacao offline. Consulte o saldo quando estiver online.');
    }
    if (tipo != TipoOperacao.deposito && saldoProvisorio(idConta) < valor) {
      throw ErroApi(400,
          'Saldo provisorio insuficiente (${reais(saldoProvisorio(idConta))}). '
          'Offline, o app nao aceita uma operacao que deixaria a conta negativa.');
    }
    final op = await _banco.enfileirar(OperacaoPendente(
      chave: _uuid.v4(),
      usuario: _usuario,
      idConta: idConta,
      tipo: tipo,
      valor: valor,
      idDestino: idDestino,
      vetorConhecido: List.of(conta.vetorAtual),
      criadaEm: DateTime.now(),
    ));
    fila.add(op);
    _notificar();
    return (
      mensagem: '${tipo.rotulo} de ${reais(valor)} guardado no aparelho. '
          'Sera sincronizado quando a Agencia $agencia responder.',
      pendente: true,
    );
  }

  // --- sincronizacao (Parte F) ------------------------------------------------------

  Future<void> sincronizar() async {
    if (sincronizando || _descartado) return;
    final aEnviar = pendentes;
    if (aEnviar.isEmpty) return;

    sincronizando = true;
    _notificar();

    // A fila preserva a ordem por agencia: enquanto uma operacao dela estiver em
    // conflito (esperando a pessoa decidir) ou a agencia nao responder, as
    // seguintes da mesma agencia esperam.
    final bloqueadas = fila
        .where((o) => o.estado == EstadoPendente.conflito)
        .map((o) => o.agencia)
        .toSet();
    final reler = <int>{};

    try {
      for (final op in aEnviar) {
        if (_descartado) return;
        if (bloqueadas.contains(op.agencia)) continue;
        try {
          final resposta = await api.sincronizar(op);
          if (_descartado) return;
          await _aoSincronizar(op, resposta);
          if (op.idDestino != null && sessao.contas.contains(op.idDestino)) {
            reler.add(op.idDestino!);
          }
        } on ErroApi catch (erro) {
          if (_descartado) return;
          if (erro.semConexao) {
            bloqueadas.add(op.agencia);
            agenciasInalcancaveis.add(op.agencia);
          } else if (erro.status == 401) {
            await _sessaoExpirada(erro);
            return;
          } else if (erro.status == 409 && erro.detalhe?['emAndamento'] == true) {
            bloqueadas.add(op.agencia); // reenvio cruzou com a primeira tentativa
          } else if (erro.status == 409 && erro.detalhe?['contaAtual'] is Map) {
            await _aoConflitar(op, erro);
            bloqueadas.add(op.agencia);
          } else {
            await _aoRejeitar(op, erro);
            reler.add(op.idConta);
          }
          _notificar();
        }
      }
    } finally {
      sincronizando = false;
      _notificar();
    }
    for (final id in reler) {
      await atualizarConta(id);
    }
  }

  Future<void> _aoSincronizar(OperacaoPendente op, Map<String, dynamic> resposta) async {
    final novoVetor =
        (resposta['vetorAtual'] as List<dynamic>).map((e) => (e as num).toInt()).toList();
    final conta = Conta.daApi(resposta['conta'] as Map<String, dynamic>, vetor: novoVetor);
    contas[conta.id] = conta;
    problemasConta.remove(conta.id);
    agenciasInalcancaveis.remove(op.agencia);
    await _banco.salvarConta(_usuario, conta);
    await _banco.removerPendente(op.id!);
    fila.remove(op);

    // Encadeamento: as proximas operacoes da mesma agencia foram feitas com o mesmo
    // vetor conhecido, e a unica mudanca desde entao foi ESTA operacao (a agencia
    // devolve o vetor do proprio evento dela). Elas passam a usar o vetor novo -
    // senao a segunda operacao da fila sempre daria conflito com a primeira.
    for (final outra in pendentes.where((o) =>
        o.agencia == op.agencia && listEquals(o.vetorConhecido, op.vetorConhecido))) {
      outra.vetorConhecido = List.of(novoVetor);
      await _banco.atualizarPendente(outra);
    }

    _avisar('${op.tipo.rotulo} de ${reais(op.valor)} sincronizado '
        '(conta ${op.idConta}). Saldo confirmado: ${reais(conta.saldo)}.');
    _notificar();
  }

  Future<void> _aoConflitar(OperacaoPendente op, ErroApi erro) async {
    final detalhe = erro.detalhe!;
    final vetorAtual =
        (detalhe['vetorAtual'] as List<dynamic>).map((e) => (e as num).toInt()).toList();
    final real = Conta.daApi(Map<String, dynamic>.from(detalhe['contaAtual'] as Map),
        vetor: vetorAtual);
    // O estado real substitui o cache: a tela passa a mostrar o saldo de verdade.
    contas[real.id] = real;
    await _banco.salvarConta(_usuario, real);

    op
      ..estado = EstadoPendente.conflito
      ..mensagem = erro.mensagem
      ..saldoReal = real.saldo
      ..vetorConflito = vetorAtual;
    await _banco.atualizarPendente(op);
    _avisar(
      '${op.tipo.rotulo} de ${reais(op.valor)} NAO foi aplicado: a conta ${op.idConta} '
      'mudou enquanto o app estava offline.',
      erro: true,
      conflito: op,
    );
  }

  Future<void> _aoRejeitar(OperacaoPendente op, ErroApi erro) async {
    op
      ..estado = EstadoPendente.rejeitada
      ..mensagem = erro.mensagem;
    await _banco.atualizarPendente(op);
    _avisar('${op.tipo.rotulo} de ${reais(op.valor)} recusado pela agencia: ${erro.mensagem}',
        erro: true);
  }

  /// Decisao da pessoa sobre um conflito (409).
  ///
  /// - reaplicar: ela viu o saldo real e confirma a operacao em cima dele. O app
  ///   reenvia com o vetor devolvido no conflito; se nada mais mudou, a agencia
  ///   aplica (ou recusa por regra de negocio, ex.: saldo insuficiente).
  /// - descartar: a operacao sai da fila sem ser aplicada.
  Future<void> resolverConflito(OperacaoPendente op, {required bool reaplicar}) async {
    if (reaplicar) {
      op
        ..vetorConhecido = op.vetorConflito ?? op.vetorConhecido
        ..estado = EstadoPendente.pendente
        ..mensagem = null
        ..saldoReal = null
        ..vetorConflito = null;
      await _banco.atualizarPendente(op);
      _notificar();
      await sincronizar();
    } else {
      await descartar(op);
    }
  }

  Future<void> descartar(OperacaoPendente op) async {
    await _banco.removerPendente(op.id!);
    fila.remove(op);
    _avisar('${op.tipo.rotulo} de ${reais(op.valor)} descartado.');
    _notificar();
  }

  // --- utilitarios --------------------------------------------------------------------

  Future<void> _sessaoExpirada(ErroApi erro) async {
    if (_descartado) return;
    await sessao.logout(
      motivo: erro.tokenExpirado
          ? 'Sua sessao expirou. Entre de novo: as operacoes pendentes continuam '
              'guardadas no aparelho e serao sincronizadas depois do login.'
          : erro.mensagem,
    );
  }

  void _avisar(String texto, {bool erro = false, OperacaoPendente? conflito}) {
    if (!_avisos.isClosed) _avisos.add(Aviso(texto, erro: erro, conflito: conflito));
  }

  void _notificar() {
    if (!_descartado) notifyListeners();
  }

  @override
  void dispose() {
    _descartado = true;
    _assinatura?.cancel();
    _timer?.cancel();
    _avisos.close();
    super.dispose();
  }
}
