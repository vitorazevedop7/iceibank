import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../config.dart';
import '../controller/banco_controller.dart';
import '../controller/lideranca_controller.dart';
import '../controller/sessao_controller.dart';
import '../model/tipos.dart';
import 'painel_lideranca.dart';

class PainelView extends StatefulWidget {
  const PainelView({super.key, required this.sessao});
  final SessaoController sessao;

  @override
  State<PainelView> createState() => _PainelViewState();
}

class _PainelViewState extends State<PainelView> {
  late final BancoController _banco;
  late final LiderancaController _lideranca;
  StreamSubscription<Aviso>? _avisos;

  @override
  void initState() {
    super.initState();
    _banco = BancoController(api: widget.sessao.api, sessao: widget.sessao);
    _lideranca = LiderancaController(widget.sessao.api)..iniciar();
    _avisos = _banco.avisos.listen(_mostrarAviso);
    _banco.iniciar();
  }

  @override
  void dispose() {
    _avisos?.cancel();
    _banco.dispose();
    _lideranca.dispose();
    super.dispose();
  }

  void _mostrarAviso(Aviso aviso) {
    if (!mounted) return;
    final tema = Theme.of(context);
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(aviso.texto),
      backgroundColor: aviso.erro ? tema.colorScheme.error : null,
      duration: const Duration(seconds: 5),
    ));
    if (aviso.conflito != null) _dialogoConflito(aviso.conflito!);
  }

  /// 409: a operacao offline nao foi aplicada. Mostra o estado REAL da conta e
  /// deixa a pessoa decidir - num banco, o app nao reaplica dinheiro sozinho.
  Future<void> _dialogoConflito(OperacaoPendente op) async {
    final reaplicar = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        icon: const Icon(Icons.sync_problem),
        title: const Text('Conflito na sincronizacao'),
        content: Text(
          '${op.descricao} de ${reais(op.valor)}, feito offline, NAO foi aplicado.\n\n'
          'Enquanto o app estava sem conexao, a conta mudou na Agencia ${op.agencia}. '
          'Saldo real agora: ${reais(op.saldoReal ?? 0)}.\n\n'
          'Quer aplicar a operacao sobre esse saldo real, ou descarta-la?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Descartar'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Aplicar sobre o saldo real'),
          ),
        ],
      ),
    );
    if (reaplicar != null && op.estado == EstadoPendente.conflito) {
      await _banco.resolverConflito(op, reaplicar: reaplicar);
    }
  }

  Future<void> _abrirConta(int idConta) async {
    final controlador = TextEditingController(text: '100');
    final saldo = await showDialog<double>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Abrir conta $idConta'),
        content: TextField(
          controller: controlador,
          decoration: const InputDecoration(labelText: 'Saldo inicial (R\$)'),
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancelar')),
          FilledButton(
            onPressed: () =>
                Navigator.pop(context, double.tryParse(controlador.text.replaceAll(',', '.'))),
            child: const Text('Abrir'),
          ),
        ],
      ),
    );
    controlador.dispose();
    if (saldo == null) return;
    try {
      await _banco.abrirConta(idConta, saldo);
      _mostrarAviso(Aviso('Conta $idConta aberta na Agencia ${ConfigAgencias.agenciaResponsavel(idConta)}.'));
    } on ErroApi catch (erro) {
      _mostrarAviso(Aviso(erro.mensagem, erro: true));
    }
  }

  @override
  Widget build(BuildContext context) {
    final sessao = widget.sessao;
    return Scaffold(
      appBar: AppBar(
        title: Text('ICEIBank - ${sessao.usuario}'),
        actions: [
          IconButton(
            tooltip: 'Sair',
            icon: const Icon(Icons.logout),
            onPressed: () => sessao.logout(),
          ),
        ],
      ),
      body: ListenableBuilder(
        listenable: _banco,
        builder: (context, _) => RefreshIndicator(
          onRefresh: () async {
            await _banco.sincronizar();
            await _banco.atualizarTudo();
            await _lideranca.consultar();
          },
          child: ListView(
            padding: const EdgeInsets.all(12),
            children: [
              _BannerConexao(banco: _banco),
              PainelLideranca(lideranca: _lideranca),
              for (final id in sessao.contas)
                _CartaoConta(banco: _banco, idConta: id, onAbrir: () => _abrirConta(id)),
              _FormularioOperacao(banco: _banco, contas: sessao.contas, onAviso: _mostrarAviso),
              _ListaFila(banco: _banco, onConflito: _dialogoConflito),
              const SizedBox(height: 24),
            ],
          ),
        ),
      ),
    );
  }
}

class _BannerConexao extends StatelessWidget {
  const _BannerConexao({required this.banco});
  final BancoController banco;

  @override
  Widget build(BuildContext context) {
    final tema = Theme.of(context);
    final String? texto;
    IconData icone = Icons.cloud_off;
    if (!banco.redeDisponivel) {
      texto = 'Modo offline: sem rede. Mostrando os ultimos dados salvos; '
          'operacoes ficam na fila e sincronizam sozinhas quando a conexao voltar.';
    } else if (banco.sincronizando) {
      texto = 'Sincronizando operacoes pendentes...';
      icone = Icons.sync;
    } else if (banco.agenciasInalcancaveis.isNotEmpty) {
      final lista = (banco.agenciasInalcancaveis.toList()..sort()).join(', ');
      texto = 'Sem conexao com a(s) agencia(s) $lista. Operacoes nelas vao para a fila.';
    } else {
      texto = null;
    }
    if (texto == null) return const SizedBox.shrink();
    return Card(
      color: tema.colorScheme.tertiaryContainer,
      child: ListTile(
        leading: banco.sincronizando
            ? const SizedBox(
                width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2))
            : Icon(icone),
        title: Text(texto, style: tema.textTheme.bodyMedium),
      ),
    );
  }
}

class _CartaoConta extends StatelessWidget {
  const _CartaoConta({required this.banco, required this.idConta, required this.onAbrir});
  final BancoController banco;
  final int idConta;
  final VoidCallback onAbrir;

  @override
  Widget build(BuildContext context) {
    final tema = Theme.of(context);
    final conta = banco.contas[idConta];
    final agencia = ConfigAgencias.agenciaResponsavel(idConta);
    final problema = banco.problemasConta[idConta];

    if (conta == null) {
      return Card(
        child: ListTile(
          leading: const Icon(Icons.account_balance_wallet_outlined),
          title: Text('Conta $idConta - Agencia $agencia'),
          subtitle: Text(problema ?? 'Sem dados salvos desta conta ainda.'),
          trailing: problema != null && problema.contains('nao encontrada')
              ? TextButton(onPressed: onAbrir, child: const Text('Abrir conta'))
              : null,
        ),
      );
    }

    final provisorio = banco.saldoProvisorio(idConta);
    final temPendente = banco.pendentes.any((o) => o.idConta == idConta);
    final desatualizada =
        !banco.redeDisponivel || banco.agenciasInalcancaveis.contains(agencia);

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text('Conta $idConta - Agencia $agencia',
                      style: tema.textTheme.titleMedium),
                ),
                if (desatualizada)
                  const Chip(
                    avatar: Icon(Icons.history, size: 16),
                    label: Text('dados salvos'),
                    visualDensity: VisualDensity.compact,
                  ),
              ],
            ),
            const SizedBox(height: 4),
            if (temPendente) ...[
              Text(reais(provisorio),
                  style: tema.textTheme.headlineSmall?.copyWith(
                      fontStyle: FontStyle.italic, color: tema.colorScheme.tertiary)),
              Row(children: [
                Icon(Icons.schedule, size: 16, color: tema.colorScheme.tertiary),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(
                    'Saldo provisorio (pendente de sincronizacao). '
                    'Confirmado pela agencia: ${reais(conta.saldo)}',
                    style: tema.textTheme.bodySmall,
                  ),
                ),
              ]),
            ] else
              Text(reais(conta.saldo), style: tema.textTheme.headlineSmall),
            const SizedBox(height: 6),
            Text(
              'Titular: ${conta.nomeAluno} | atualizado as ${horaCurta(conta.atualizadaEm)} | '
              'vetor ${vetorTexto(conta.vetorAtual)}',
              style: tema.textTheme.bodySmall,
            ),
            if (problema != null)
              Text(problema, style: TextStyle(color: tema.colorScheme.error)),
          ],
        ),
      ),
    );
  }
}

class _FormularioOperacao extends StatefulWidget {
  const _FormularioOperacao(
      {required this.banco, required this.contas, required this.onAviso});
  final BancoController banco;
  final List<int> contas;
  final void Function(Aviso) onAviso;

  @override
  State<_FormularioOperacao> createState() => _FormularioOperacaoState();
}

class _FormularioOperacaoState extends State<_FormularioOperacao> {
  TipoOperacao _tipo = TipoOperacao.deposito;
  late int _conta = widget.contas.first;
  final _valor = TextEditingController();
  final _destino = TextEditingController();
  bool _enviando = false;
  String? _erro;

  @override
  void dispose() {
    _valor.dispose();
    _destino.dispose();
    super.dispose();
  }

  Future<void> _enviar() async {
    final valor = double.tryParse(_valor.text.replaceAll(',', '.'));
    final destino = int.tryParse(_destino.text.trim());
    if (valor == null || valor <= 0) {
      setState(() => _erro = 'Informe um valor positivo.');
      return;
    }
    if (_tipo == TipoOperacao.transferencia && (destino == null || destino < 0)) {
      setState(() => _erro = 'Informe a conta de destino.');
      return;
    }
    if (_tipo == TipoOperacao.transferencia && destino == _conta) {
      setState(() => _erro = 'Origem e destino sao a mesma conta.');
      return;
    }
    setState(() {
      _enviando = true;
      _erro = null;
    });
    try {
      final resultado = await widget.banco.executar(_tipo, _conta, valor,
          idDestino: _tipo == TipoOperacao.transferencia ? destino : null);
      _valor.clear();
      widget.onAviso(Aviso(resultado.mensagem));
    } on ErroApi catch (erro) {
      // Erros da API ficam visiveis no proprio formulario: saldo insuficiente,
      // conta nao encontrada, 403, etc. (o 401 ja levou a tela de login).
      if (mounted) setState(() => _erro = erro.mensagem);
    } finally {
      if (mounted) setState(() => _enviando = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final tema = Theme.of(context);
    final destinoAgencia = int.tryParse(_destino.text.trim());
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('Nova operacao', style: tema.textTheme.titleMedium),
            const SizedBox(height: 12),
            SegmentedButton<TipoOperacao>(
              segments: const [
                ButtonSegment(value: TipoOperacao.deposito, label: Text('Deposito')),
                ButtonSegment(value: TipoOperacao.saque, label: Text('Saque')),
                ButtonSegment(value: TipoOperacao.transferencia, label: Text('Transf.')),
              ],
              selected: {_tipo},
              onSelectionChanged: (s) => setState(() {
                _tipo = s.first;
                _erro = null;
              }),
            ),
            const SizedBox(height: 12),
            DropdownButtonFormField<int>(
              initialValue: _conta,
              decoration: InputDecoration(
                labelText: _tipo == TipoOperacao.transferencia ? 'Conta de origem' : 'Conta',
              ),
              items: [
                for (final id in widget.contas)
                  DropdownMenuItem(
                    value: id,
                    child: Text('Conta $id (Agencia ${ConfigAgencias.agenciaResponsavel(id)})'),
                  ),
              ],
              onChanged: (id) => setState(() => _conta = id ?? _conta),
            ),
            if (_tipo == TipoOperacao.transferencia)
              TextField(
                controller: _destino,
                decoration: InputDecoration(
                  labelText: 'Conta de destino',
                  helperText: destinoAgencia == null
                      ? null
                      : ConfigAgencias.agenciaResponsavel(destinoAgencia) ==
                              ConfigAgencias.agenciaResponsavel(_conta)
                          ? 'Mesma agencia: transferencia local'
                          : 'Entre agencias: credito via RabbitMQ '
                              '(Agencia ${ConfigAgencias.agenciaResponsavel(destinoAgencia)})',
                ),
                keyboardType: TextInputType.number,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                onChanged: (_) => setState(() {}),
              ),
            TextField(
              controller: _valor,
              decoration: const InputDecoration(labelText: 'Valor (R\$)'),
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              onSubmitted: (_) => _enviar(),
            ),
            if (_erro != null) ...[
              const SizedBox(height: 8),
              Text(_erro!, style: TextStyle(color: tema.colorScheme.error)),
            ],
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: _enviando ? null : _enviar,
              icon: Icon(widget.banco.redeDisponivel ? Icons.send : Icons.schedule_send),
              label: Text(widget.banco.redeDisponivel ? 'Confirmar' : 'Guardar para sincronizar'),
            ),
          ],
        ),
      ),
    );
  }
}

class _ListaFila extends StatelessWidget {
  const _ListaFila({required this.banco, required this.onConflito});
  final BancoController banco;
  final Future<void> Function(OperacaoPendente) onConflito;

  @override
  Widget build(BuildContext context) {
    final tema = Theme.of(context);
    if (banco.fila.isEmpty) return const SizedBox.shrink();
    return Card(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
              child: Text('Fila offline (${banco.fila.length})',
                  style: tema.textTheme.titleMedium),
            ),
            for (final op in banco.fila) _ItemFila(op: op, banco: banco, onConflito: onConflito),
          ],
        ),
      ),
    );
  }
}

class _ItemFila extends StatelessWidget {
  const _ItemFila({required this.op, required this.banco, required this.onConflito});
  final OperacaoPendente op;
  final BancoController banco;
  final Future<void> Function(OperacaoPendente) onConflito;

  @override
  Widget build(BuildContext context) {
    final tema = Theme.of(context);
    final (IconData icone, Color cor, String estado) = switch (op.estado) {
      EstadoPendente.pendente => (Icons.schedule, tema.colorScheme.tertiary, 'Pendente'),
      EstadoPendente.conflito => (Icons.sync_problem, tema.colorScheme.error, 'Conflito'),
      EstadoPendente.rejeitada => (Icons.block, tema.colorScheme.error, 'Recusada'),
    };
    final linhas = <String>[
      '$estado | feita as ${horaCurta(op.criadaEm)} | vetor conhecido ${vetorTexto(op.vetorConhecido)}',
      if (op.estado == EstadoPendente.conflito)
        'A conta mudou enquanto o app estava offline. Saldo real: ${reais(op.saldoReal ?? 0)} '
            '(vetor ${vetorTexto(op.vetorConflito ?? const [])}).',
      if (op.estado == EstadoPendente.rejeitada && op.mensagem != null) op.mensagem!,
    ];
    return ListTile(
      leading: Icon(icone, color: cor),
      title: Text('${op.descricao}: ${reais(op.valor)}'),
      subtitle: Text(linhas.join('\n')),
      isThreeLine: linhas.length > 1,
      trailing: switch (op.estado) {
        EstadoPendente.pendente => null,
        EstadoPendente.conflito =>
          TextButton(onPressed: () => onConflito(op), child: const Text('Resolver')),
        EstadoPendente.rejeitada => IconButton(
            tooltip: 'Remover da lista',
            icon: const Icon(Icons.close),
            onPressed: () => banco.descartar(op),
          ),
      },
    );
  }
}
