import 'package:flutter/material.dart';

import '../config.dart';
import '../controller/lideranca_controller.dart';
import '../model/tipos.dart';

/// Painel da lider atual + agencias ativas + trocas observadas.
class PainelLideranca extends StatelessWidget {
  const PainelLideranca({super.key, required this.lideranca});
  final LiderancaController lideranca;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: lideranca,
      builder: (context, _) {
        final tema = Theme.of(context);
        final l = lideranca;
        final String titulo;
        final String detalhe;
        if (l.ultimaConsulta == null) {
          titulo = 'Consultando...';
          detalhe = 'Perguntando as agencias quem e a lider';
        } else if (!l.algumaOnline) {
          titulo = l.lider == null ? 'Sem resposta' : 'Agencia ${l.lider}?';
          detalhe = 'Nenhuma agencia respondeu. '
              '${l.lider == null ? '' : 'Ultima lider conhecida: Agencia ${l.lider}.'}';
        } else if (l.lider == null) {
          titulo = 'Eleicao em andamento';
          detalhe = 'A Agencia ${l.fonte} ainda nao conhece a nova lider';
        } else {
          titulo = 'Agencia ${l.lider}';
          detalhe = 'Informado pela Agencia ${l.fonte} as ${horaCurta(l.ultimaConsulta!)}'
              ' (atualiza a cada ${Intervalos.lideranca.inSeconds}s)';
        }

        return Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Icons.workspace_premium, color: tema.colorScheme.primary),
                    const SizedBox(width: 8),
                    Text('Lider atual (Bully)', style: tema.textTheme.titleMedium),
                  ],
                ),
                const SizedBox(height: 8),
                AnimatedSwitcher(
                  duration: const Duration(milliseconds: 250),
                  child: Text(
                    titulo,
                    key: ValueKey(titulo),
                    style: tema.textTheme.headlineMedium
                        ?.copyWith(color: tema.colorScheme.primary, fontWeight: FontWeight.w600),
                  ),
                ),
                Text(detalhe, style: tema.textTheme.bodySmall),
                if (l.algumaOnline && l.liderSemResposta)
                  _Alerta(
                    'A Agencia ${l.lider} nao responde. As outras ainda nao perceberam - '
                    'nova eleicao no proximo heartbeat.',
                  ),
                if (l.divergencia)
                  const _Alerta('As agencias ainda discordam sobre a lider: transicao em andamento.'),
                const SizedBox(height: 12),
                Text('Agencias ativas', style: tema.textTheme.labelLarge),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final id in ConfigAgencias.ids) _ChipAgencia(l.agencias[id]!, l.lider),
                  ],
                ),
                if (l.historico.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  Text('Trocas observadas pelo app', style: tema.textTheme.labelLarge),
                  for (final t in l.historico.take(4))
                    Text(
                      '${horaCurta(t.quando)}  '
                      '${t.de == null ? 'Agencia ${t.para} (primeira leitura)' : 'Agencia ${t.de} -> Agencia ${t.para}'}',
                      style: tema.textTheme.bodySmall,
                    ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}

class _ChipAgencia extends StatelessWidget {
  const _ChipAgencia(this.estado, this.lider);
  final EstadoAgencia estado;
  final int? lider;

  @override
  Widget build(BuildContext context) {
    final tema = Theme.of(context);
    final cor = estado.online ? Colors.green : tema.colorScheme.error;
    final ehLider = estado.online && estado.id == lider;
    final visao = !estado.online
        ? 'fora do ar'
        : estado.liderAtual == null
            ? 've: eleicao'
            : 've lider: ${estado.liderAtual}';
    return Chip(
      avatar: Icon(ehLider ? Icons.workspace_premium : Icons.circle, size: 16, color: cor),
      label: Text('Agencia ${estado.id} - $visao'),
      side: ehLider ? BorderSide(color: tema.colorScheme.primary, width: 2) : null,
    );
  }
}

class _Alerta extends StatelessWidget {
  const _Alerta(this.texto);
  final String texto;

  @override
  Widget build(BuildContext context) {
    final tema = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.sync_problem, size: 18, color: tema.colorScheme.tertiary),
          const SizedBox(width: 6),
          Expanded(child: Text(texto, style: tema.textTheme.bodySmall)),
        ],
      ),
    );
  }
}
