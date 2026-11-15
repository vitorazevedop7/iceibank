import 'package:flutter/material.dart';

import '../controller/sessao_controller.dart';
import '../model/tipos.dart';

class LoginView extends StatefulWidget {
  const LoginView({super.key, required this.sessao});
  final SessaoController sessao;

  @override
  State<LoginView> createState() => _LoginViewState();
}

class _LoginViewState extends State<LoginView> {
  final _usuario = TextEditingController(text: 'ana');
  final _senha = TextEditingController();
  late final _host = TextEditingController(text: widget.sessao.hostSalvo);
  late final _offset = TextEditingController(text: '${widget.sessao.offsetSalvo}');
  bool _entrando = false;
  String? _erro;

  @override
  void dispose() {
    _usuario.dispose();
    _senha.dispose();
    _host.dispose();
    _offset.dispose();
    super.dispose();
  }

  Future<void> _entrar() async {
    setState(() {
      _entrando = true;
      _erro = null;
    });
    try {
      await widget.sessao.login(
        _usuario.text.trim(),
        _senha.text,
        _host.text.trim(),
        int.tryParse(_offset.text.trim()) ?? 0,
      );
    } on ErroApi catch (erro) {
      if (mounted) setState(() => _erro = erro.mensagem);
    } finally {
      if (mounted) setState(() => _entrando = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final tema = Theme.of(context);
    final aviso = widget.sessao.aviso;
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: AutofillGroup(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Icon(Icons.account_balance, size: 56, color: tema.colorScheme.primary),
                    const SizedBox(height: 8),
                    Text('ICEIBank',
                        textAlign: TextAlign.center, style: tema.textTheme.headlineMedium),
                    Text('3 agencias, uma lider eleita',
                        textAlign: TextAlign.center, style: tema.textTheme.bodyMedium),
                    const SizedBox(height: 24),
                    if (aviso != null)
                      Card(
                        color: tema.colorScheme.tertiaryContainer,
                        child: Padding(
                          padding: const EdgeInsets.all(12),
                          child: Text(aviso),
                        ),
                      ),
                    TextField(
                      controller: _usuario,
                      decoration: const InputDecoration(labelText: 'Usuario'),
                      autofillHints: const [AutofillHints.username],
                      textInputAction: TextInputAction.next,
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: _senha,
                      decoration: const InputDecoration(labelText: 'Senha'),
                      obscureText: true,
                      autofillHints: const [AutofillHints.password],
                      onSubmitted: (_) => _entrar(),
                    ),
                    const SizedBox(height: 12),
                    ExpansionTile(
                      tilePadding: EdgeInsets.zero,
                      title: Text('Servidor: ${_host.text}', style: tema.textTheme.bodyMedium),
                      children: [
                        TextField(
                          controller: _host,
                          decoration: const InputDecoration(
                            labelText: 'Endereco das agencias',
                            helperText: 'Emulador Android: 10.0.2.2. Celular fisico: IP do '
                                'computador na rede (ex.: 192.168.0.10).',
                            helperMaxLines: 2,
                          ),
                          keyboardType: TextInputType.url,
                          onChanged: (_) => setState(() {}),
                        ),
                        TextField(
                          controller: _offset,
                          decoration: const InputDecoration(
                            labelText: 'OFFSET das portas',
                            helperText: 'Portas 4000+OFFSET, 4001+OFFSET e 4002+OFFSET',
                          ),
                          keyboardType: TextInputType.number,
                        ),
                        const SizedBox(height: 12),
                      ],
                    ),
                    if (_erro != null) ...[
                      const SizedBox(height: 8),
                      Text(_erro!, style: TextStyle(color: tema.colorScheme.error)),
                    ],
                    const SizedBox(height: 16),
                    FilledButton(
                      onPressed: _entrando ? null : _entrar,
                      child: _entrando
                          ? const SizedBox(
                              width: 20,
                              height: 20,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Text('Entrar'),
                    ),
                    const SizedBox(height: 16),
                    Text(
                      'Usuarios de teste: ana, bruno, carla (senha123)',
                      textAlign: TextAlign.center,
                      style: tema.textTheme.bodySmall,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
