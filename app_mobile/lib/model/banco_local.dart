import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import 'tipos.dart';

/// Armazenamento local (SQLite via sqflite). Duas tabelas:
///
/// - `contas`: ultimo saldo e vetor CONFIRMADOS de cada conta consultada. E o que a
///   tela mostra quando nao ha conexao.
/// - `pendentes`: a fila de operacoes feitas offline, em ordem de criacao. So sai
///   da fila quando a agencia confirma (ou quando a pessoa descarta um conflito).
///
/// Tudo e separado por usuario: se outra pessoa logar no mesmo aparelho, nao ve
/// nem sincroniza as operacoes de quem saiu.
class BancoLocal {
  Future<Database>? _db;

  Future<Database> get _banco => _db ??= _abrir();

  Future<Database> _abrir() async {
    final caminho = p.join(await getDatabasesPath(), 'iceibank.db');
    return openDatabase(
      caminho,
      version: 1,
      onCreate: (db, versao) async {
        await db.execute('''
          CREATE TABLE contas (
            usuario TEXT NOT NULL,
            id INTEGER NOT NULL,
            nome TEXT NOT NULL,
            saldo REAL NOT NULL,
            vetor TEXT NOT NULL,
            atualizada_em TEXT NOT NULL,
            PRIMARY KEY (usuario, id)
          )
        ''');
        await db.execute('''
          CREATE TABLE pendentes (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            chave TEXT NOT NULL UNIQUE,
            usuario TEXT NOT NULL,
            id_conta INTEGER NOT NULL,
            tipo TEXT NOT NULL,
            valor REAL NOT NULL,
            id_destino INTEGER,
            vetor TEXT NOT NULL,
            estado TEXT NOT NULL,
            mensagem TEXT,
            saldo_real REAL,
            vetor_conflito TEXT,
            criada_em TEXT NOT NULL
          )
        ''');
      },
    );
  }

  Future<void> salvarConta(String usuario, Conta conta) async {
    final db = await _banco;
    await db.insert('contas', conta.paraBanco(usuario),
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<List<Conta>> contas(String usuario) async {
    final db = await _banco;
    final linhas = await db.query('contas',
        where: 'usuario = ?', whereArgs: [usuario], orderBy: 'id');
    return linhas.map(Conta.doBanco).toList();
  }

  Future<void> removerConta(String usuario, int id) async {
    final db = await _banco;
    await db.delete('contas', where: 'usuario = ? AND id = ?', whereArgs: [usuario, id]);
  }

  Future<OperacaoPendente> enfileirar(OperacaoPendente op) async {
    final db = await _banco;
    final id = await db.insert('pendentes', op.paraBanco());
    return OperacaoPendente.doBanco({...op.paraBanco(), 'id': id});
  }

  Future<List<OperacaoPendente>> pendentes(String usuario) async {
    final db = await _banco;
    final linhas = await db.query('pendentes',
        where: 'usuario = ?', whereArgs: [usuario], orderBy: 'id');
    return linhas.map(OperacaoPendente.doBanco).toList();
  }

  Future<void> atualizarPendente(OperacaoPendente op) async {
    final db = await _banco;
    await db.update('pendentes', op.paraBanco(), where: 'id = ?', whereArgs: [op.id]);
  }

  Future<void> removerPendente(int id) async {
    final db = await _banco;
    await db.delete('pendentes', where: 'id = ?', whereArgs: [id]);
  }
}
