import 'package:flutter/material.dart';

import 'controller/sessao_controller.dart';
import 'model/api_cliente.dart';
import 'view/login_view.dart';
import 'view/painel_view.dart';

/// ICEIBank mobile (Sprint 3).
///
/// Arquitetura MVC, a mesma do frontend web do Sprint 1:
///   - model/      cliente HTTP, armazenamento local (SQLite) e sessao
///   - controller/ estado e regras de tela (ChangeNotifier, sem pacote extra)
///   - view/       widgets que so desenham o estado e repassam acoes
void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const IceibankApp());
}

class IceibankApp extends StatefulWidget {
  const IceibankApp({super.key});

  @override
  State<IceibankApp> createState() => _IceibankAppState();
}

class _IceibankAppState extends State<IceibankApp> {
  final _api = ApiCliente();
  late final _sessao = SessaoController(_api)..carregar();

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'ICEIBank',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorSchemeSeed: const Color(0xFF0B5FA5),
        useMaterial3: true,
      ),
      darkTheme: ThemeData(
        colorSchemeSeed: const Color(0xFF0B5FA5),
        brightness: Brightness.dark,
        useMaterial3: true,
      ),
      home: ListenableBuilder(
        listenable: _sessao,
        builder: (context, _) {
          if (_sessao.carregando) {
            return const Scaffold(body: Center(child: CircularProgressIndicator()));
          }
          if (!_sessao.logado) return LoginView(sessao: _sessao);
          // A chave recria o painel (e seus controllers) a cada novo login.
          return PainelView(key: ValueKey(_sessao.usuario), sessao: _sessao);
        },
      ),
    );
  }
}
