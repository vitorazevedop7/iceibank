import 'package:flutter/foundation.dart';

import '../config.dart';
import '../model/api_cliente.dart';
import '../model/sessao.dart';
import '../model/tipos.dart';

/// Controller de sessao: login, logout e expiracao do JWT.
class SessaoController extends ChangeNotifier {
  SessaoController(this.api);

  final ApiCliente api;
  final _armazenamento = ArmazenamentoSessao();

  SessaoArmazenada? _sessao;
  bool carregando = true;

  /// Mensagem mostrada na tela de login (ex.: "sessao expirada").
  String? aviso;

  /// Ultimo endereco usado, para preencher a tela de login.
  String hostSalvo = ConfigAgencias.hostPadrao();
  int offsetSalvo = 0;

  bool get logado => _sessao != null;
  String get usuario => _sessao!.usuario;
  List<int> get contas => _sessao!.contas;

  /// Restaura a sessao salva. Um token vencido e mantido de proposito: offline, o
  /// app ainda mostra o cache e aceita operacoes na fila; o 401 da primeira
  /// requisicao online e que encerra a sessao (ver BancoController).
  Future<void> carregar() async {
    final endereco = await _armazenamento.ultimoEndereco();
    hostSalvo = endereco.host ?? hostSalvo;
    offsetSalvo = endereco.offset;
    final salva = await _armazenamento.carregar();
    if (salva != null) {
      _sessao = salva;
      api.config = ConfigAgencias(host: salva.host, offset: salva.offset);
      api.token = salva.token;
    }
    carregando = false;
    notifyListeners();
  }

  /// Qualquer agencia emite o token (a chave e compartilhada entre as 3), entao o
  /// login tenta a 0, 1 e 2 em ordem: com uma agencia fora do ar, ainda entra.
  Future<void> login(String usuario, String senha, String host, int offset) async {
    api.config = ConfigAgencias(host: host, offset: offset);
    api.token = null;
    ErroApi? ultimoErro;
    for (final agencia in ConfigAgencias.ids) {
      try {
        final resposta = await api.login(agencia, usuario, senha);
        final token = resposta['access_token'] as String;
        final claims = SessaoArmazenada.lerClaims(token);
        await _armazenamento.salvar(token, host, offset);
        _sessao = SessaoArmazenada(
          token: token,
          usuario: claims.usuario,
          contas: claims.contas,
          expiraEm: claims.expiraEm,
          host: host,
          offset: offset,
        );
        hostSalvo = host;
        offsetSalvo = offset;
        api.token = token;
        aviso = null;
        notifyListeners();
        return;
      } on ErroApi catch (erro) {
        if (!erro.semConexao) rethrow; // 401 de senha errada: nao adianta outra agencia
        ultimoErro = erro;
      }
    }
    throw ErroApi(0,
        'Nenhuma das 3 agencias respondeu em $host (portas ${4000 + offset}-${4002 + offset}). '
        '${ultimoErro?.mensagem ?? ''}');
  }

  Future<void> logout({String? motivo}) async {
    await _armazenamento.limparToken();
    _sessao = null;
    api.token = null;
    aviso = motivo;
    notifyListeners();
  }
}
