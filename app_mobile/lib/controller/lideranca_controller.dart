import 'dart:async';

import 'package:flutter/widgets.dart';

import '../config.dart';
import '../model/api_cliente.dart';
import '../model/tipos.dart';

/// O que uma agencia respondeu na ultima consulta de /bully/lider.
class EstadoAgencia {
  const EstadoAgencia(this.id, {required this.online, this.liderAtual});
  final int id;
  final bool online;

  /// A lider que ESTA agencia conhece (null = eleicao em andamento).
  final int? liderAtual;
}

class TrocaLideranca {
  const TrocaLideranca({required this.de, required this.para, required this.quando});
  final int? de;
  final int para;
  final DateTime quando;
}

/// Painel de lideranca: consulta periodicamente quem e a lider, sem a pessoa
/// precisar atualizar a tela.
///
/// A cada ciclo as 3 agencias sao consultadas em paralelo (timeout curto). A lider
/// exibida e a resposta da agencia PREFERIDA (a ultima que respondeu); se ela nao
/// responder, vale a proxima na ordem - e o "tentar outra antes de desistir" do
/// roteiro, sem pagar um timeout por agencia fora do ar. As respostas das outras
/// alimentam o indicador de agencias ativas (funcionalidade adicional).
///
/// So consulta com o app em primeiro plano: em segundo plano o polling para, para
/// nao gastar bateria nem dados.
class LiderancaController extends ChangeNotifier with WidgetsBindingObserver {
  LiderancaController(this.api);

  final ApiCliente api;

  Timer? _timer;
  bool _consultando = false;
  bool _descartado = false;
  int _preferida = 0;
  int? _ultimaLiderVista;

  /// Lider exibida. null = ninguem respondeu ou eleicao em andamento.
  int? lider;

  /// Agencia que informou a lider exibida.
  int? fonte;
  Map<int, EstadoAgencia> agencias = {
    for (final id in ConfigAgencias.ids) id: EstadoAgencia(id, online: false),
  };
  DateTime? ultimaConsulta;
  final List<TrocaLideranca> historico = [];

  bool get algumaOnline => agencias.values.any((a) => a.online);

  /// A lider informada nao respondeu ao proprio /bully/lider: ela caiu e as outras
  /// agencias ainda nao perceberam (ate um heartbeat de atraso).
  bool get liderSemResposta => lider != null && agencias[lider]?.online == false;

  /// Agencias online discordam sobre a lider: transicao em andamento.
  bool get divergencia =>
      agencias.values.where((a) => a.online).map((a) => a.liderAtual).toSet().length > 1;

  void iniciar() {
    WidgetsBinding.instance.addObserver(this);
    _retomar();
  }

  void _retomar() {
    _timer?.cancel();
    consultar();
    _timer = Timer.periodic(Intervalos.lideranca, (_) => consultar());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState estado) {
    if (estado == AppLifecycleState.resumed) {
      _retomar();
    } else if (estado == AppLifecycleState.paused) {
      _timer?.cancel();
    }
  }

  Future<EstadoAgencia> _consultarUma(int id) async {
    try {
      return EstadoAgencia(id, online: true, liderAtual: await api.lider(id));
    } on ErroApi {
      return EstadoAgencia(id, online: false);
    }
  }

  Future<void> consultar() async {
    if (_consultando) return;
    _consultando = true;
    try {
      final respostas = await Future.wait(ConfigAgencias.ids.map(_consultarUma));
      if (_descartado) return;
      agencias = {for (final r in respostas) r.id: r};

      final ordem = [_preferida, ...ConfigAgencias.ids.where((id) => id != _preferida)];
      final quemRespondeu = ordem.where((id) => agencias[id]!.online);
      final novaFonte = quemRespondeu.isEmpty ? null : quemRespondeu.first;

      fonte = novaFonte;
      if (novaFonte != null) {
        _preferida = novaFonte;
        final novoLider = agencias[novaFonte]!.liderAtual;
        if (novoLider != null && novoLider != _ultimaLiderVista) {
          historico.insert(0,
              TrocaLideranca(de: _ultimaLiderVista, para: novoLider, quando: DateTime.now()));
          if (historico.length > 8) historico.removeLast();
          _ultimaLiderVista = novoLider;
        }
        lider = novoLider;
      }
      // Se ninguem respondeu, mantem a ultima lider conhecida na tela, marcada como
      // desatualizada pela view (algumaOnline == false).
      ultimaConsulta = DateTime.now();
      notifyListeners();
    } finally {
      _consultando = false;
    }
  }

  @override
  void dispose() {
    _descartado = true;
    _timer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }
}
