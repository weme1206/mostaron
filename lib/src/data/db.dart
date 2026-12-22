import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import '../models/models.dart';
import '../services/memory_helper.dart' show memoryKey;

class AppDatabase {
  AppDatabase._();
  static final AppDatabase instance = AppDatabase._();

  /// 使用同一套建表逻辑的独立数据库，供回归测试使用。
  AppDatabase.withDatabaseFactory(DatabaseFactory factory, String path) {
    _init = factory.openDatabase(path, options: OpenDatabaseOptions(
      version: 12,
      onCreate: (db, _) => _createTables(db),
      onUpgrade: _upgrade,
    ));
  }

  Future<Database>? _init;

  Database? _db;

  Future<Database> get db async {
    _db ??= await (_init ??= _open());
    return _db!;
  }

  /// 是否桌面平台（Windows / macOS / Linux）。
  /// 桌面没有 sqflite 原生实现，需要换用 sqflite_common_ffi。
  static bool get isDesktop =>
      !kIsWeb && (Platform.isWindows || Platform.isMacOS || Platform.isLinux);

  Future<Database> _open() async {
    final String path;
    if (isDesktop) {
      // 桌面：初始化 ffi 工厂，并把库放到应用支持目录（随用户数据，不随安装目录）
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      final dir = await getApplicationSupportDirectory();
      if (!dir.existsSync()) dir.createSync(recursive: true);
      path = p.join(dir.path, 'mostaron.db');
    } else {
      final dir = await getDatabasesPath();
      path = p.join(dir, 'mostaron.db');
    }
    return openDatabase(
      path,
      version: 12,
      onCreate: (db, v) async {
        await _createTables(db);
      },
      onUpgrade: _upgrade,
    );
  }

  Future<void> _createTables(Database db) async {
    await db.execute('''
      CREATE TABLE providers (
        id TEXT PRIMARY KEY, name TEXT, base_url TEXT, api_key TEXT,
        model TEXT, models TEXT, is_default INTEGER
      )
    ''');
    await db.execute('''
      CREATE TABLE characters (
        id TEXT PRIMARY KEY, name TEXT, avatar TEXT, persona TEXT,
        personality TEXT, tone TEXT, background TEXT, greeting TEXT,
        chat_background TEXT, provider_id TEXT, model TEXT,
        reply_style TEXT, worldbook_ids TEXT, settings_json TEXT,
        user_name TEXT, user_gender TEXT, user_relation TEXT, user_background TEXT,
        pinned INTEGER, last_activity INTEGER,
        scenario TEXT, example_dialogue TEXT, creator_notes TEXT,
        system_prompt TEXT, post_history_instructions TEXT, alt_greetings TEXT,
        tags TEXT, creator TEXT, character_version TEXT, extensions TEXT,
        created_at INTEGER
      )
    ''');
    await db.execute('''
      CREATE TABLE sessions (
        id TEXT PRIMARY KEY, character_id TEXT, title TEXT,
        created_at INTEGER, updated_at INTEGER
      )
    ''');
    await db.execute('''
      CREATE TABLE messages (
        id TEXT PRIMARY KEY, session_id TEXT, group_id TEXT, role TEXT,
        content TEXT, reasoning TEXT, sender_id TEXT, created_at INTEGER,
        meta TEXT
      )
    ''');
    await db.execute('''
      CREATE TABLE groups (
        id TEXT PRIMARY KEY, name TEXT, avatar TEXT, background TEXT,
        member_ids TEXT, reply_mode TEXT, max_replies INTEGER,
        user_name TEXT, user_gender TEXT, user_relation TEXT, user_background TEXT,
        pinned INTEGER, provider_id TEXT, model TEXT, reply_style TEXT,
        auto_memory_every INTEGER, last_activity INTEGER, worldbook_ids TEXT,
        memory_mode TEXT, created_at INTEGER, updated_at INTEGER
      )
    ''');
    await db.execute('''
      CREATE TABLE memories (
        id TEXT PRIMARY KEY, character_id TEXT, content TEXT,
        pinned INTEGER, created_at INTEGER, kind TEXT, summary_of TEXT
      )
    ''');
    await db.execute('''
      CREATE TABLE worldbook (
        id TEXT PRIMARY KEY, character_id TEXT, name TEXT,
        keywords TEXT, content TEXT, enabled INTEGER, created_at INTEGER
      )
    ''');
    await db.execute('CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT)');
    await _createIndexes(db);
    await _createMemoryBackups(db);
    await _memoryV12(db);
  }

  Future<void> _memoryV12(Database db) async {
    for (final field in [
      'event_at INTEGER',
      'original_event_at INTEGER',
      'updated_at INTEGER',
      'locked INTEGER DEFAULT 0',
      'origin TEXT',
    ]) {
      await db.execute('ALTER TABLE memories ADD COLUMN $field');
    }
    // Legacy manual IDs used epoch microseconds. Never guess for foreign IDs.
    await db.execute("""
      UPDATE memories SET created_at = CAST(id AS INTEGER) / 1000, origin='manual'
      WHERE created_at=0 AND length(id)=16 AND id NOT GLOB '*[^0-9]*'
        AND CAST(id AS INTEGER) BETWEEN 1000000000000000 AND 4102444800000000
    """);
    await db.execute(
      """CREATE TABLE memory_history(
      seq INTEGER PRIMARY KEY AUTOINCREMENT, memory_id TEXT NOT NULL,
      saved_at INTEGER NOT NULL, action TEXT NOT NULL, snapshot TEXT NOT NULL)""",
    );
    await db.execute(
      'CREATE INDEX history_memory ON memory_history(memory_id, seq)',
    );
    await db.execute(
      'CREATE TABLE memory_cache(memory_id TEXT PRIMARY KEY, stamp TEXT NOT NULL)',
    );
    await db.execute(
      """CREATE TRIGGER purge_memory AFTER DELETE ON memories BEGIN
      DELETE FROM memory_history WHERE memory_id=OLD.id;
      DELETE FROM memory_cache WHERE memory_id=OLD.id;
    END""",
    );
    await db.execute(
      """CREATE TRIGGER invalidate_memory AFTER UPDATE ON memories BEGIN
      DELETE FROM memory_cache WHERE memory_id=OLD.id;
    END""",
    );
  }

  Future<void> _createMemoryBackups(Database db) => db.execute('''
    CREATE TABLE IF NOT EXISTS memory_backups (
      owner TEXT NOT NULL, slot TEXT NOT NULL, saved_at INTEGER NOT NULL,
      snapshot TEXT NOT NULL, PRIMARY KEY(owner, slot)
    )
  ''');

  /// 索引：消息按会话/群聊 + 时间、记忆按归属 + 时间、会话按角色。
  /// 没有这些索引时，几千条消息后的 count/分页/查找定位全是全表扫描。
  Future<void> _createIndexes(Database db) async {
    const list = [
      'CREATE INDEX IF NOT EXISTS idx_messages_session ON messages(session_id, created_at)',
      'CREATE INDEX IF NOT EXISTS idx_messages_group ON messages(group_id, created_at)',
      'CREATE INDEX IF NOT EXISTS idx_memories_owner ON memories(character_id, created_at)',
      'CREATE INDEX IF NOT EXISTS idx_sessions_char ON sessions(character_id, updated_at)',
      'CREATE INDEX IF NOT EXISTS idx_worldbook_owner ON worldbook(character_id, created_at)',
    ];
    for (final sql in list) {
      try {
        await db.execute(sql);
      } catch (_) {}
    }
  }

  Future<void> _upgrade(Database db, int oldV, int newV) async {
    if (oldV < 2) {
      try {
        await db.execute('ALTER TABLE characters ADD COLUMN reply_style TEXT');
      } catch (_) {}
      try {
        await db.execute('ALTER TABLE messages ADD COLUMN group_id TEXT');
      } catch (_) {}
      try {
        await db.execute('ALTER TABLE messages ADD COLUMN sender_id TEXT');
      } catch (_) {}
      try {
        await db.execute('''
          CREATE TABLE groups (
            id TEXT PRIMARY KEY, name TEXT, avatar TEXT, background TEXT,
            member_ids TEXT, reply_mode TEXT, max_replies INTEGER, created_at INTEGER
          )
        ''');
      } catch (_) {}
    }
    if (oldV < 3) {
      try {
        await db.execute('ALTER TABLE providers ADD COLUMN models TEXT');
      } catch (_) {}
      try {
        await db.execute('ALTER TABLE characters ADD COLUMN settings_json TEXT');
      } catch (_) {}
      try {
        await db.execute('ALTER TABLE characters ADD COLUMN user_name TEXT');
      } catch (_) {}
      try {
        await db.execute('ALTER TABLE characters ADD COLUMN user_gender TEXT');
      } catch (_) {}
      try {
        await db.execute('ALTER TABLE characters ADD COLUMN user_relation TEXT');
      } catch (_) {}
      try {
        await db.execute('ALTER TABLE characters ADD COLUMN user_background TEXT');
      } catch (_) {}
      try {
        await db.execute('ALTER TABLE groups ADD COLUMN user_name TEXT');
      } catch (_) {}
      try {
        await db.execute('ALTER TABLE groups ADD COLUMN user_gender TEXT');
      } catch (_) {}
      try {
        await db.execute('ALTER TABLE groups ADD COLUMN user_relation TEXT');
      } catch (_) {}
      try {
        await db.execute('ALTER TABLE groups ADD COLUMN user_background TEXT');
      } catch (_) {}
      try {
        await db.execute('ALTER TABLE groups ADD COLUMN updated_at INTEGER');
      } catch (_) {}
    }
    if (oldV < 4) {
      try {
        await db.execute('ALTER TABLE characters ADD COLUMN pinned INTEGER');
      } catch (_) {}
      try {
        await db.execute('ALTER TABLE groups ADD COLUMN pinned INTEGER');
      } catch (_) {}
    }
    if (oldV < 5) {
      try {
        await db.execute('ALTER TABLE messages ADD COLUMN reasoning TEXT');
      } catch (_) {}
      try {
        await db.execute('ALTER TABLE characters ADD COLUMN last_activity INTEGER');
      } catch (_) {}
      try {
        await db.execute('ALTER TABLE groups ADD COLUMN provider_id TEXT');
      } catch (_) {}
      try {
        await db.execute('ALTER TABLE groups ADD COLUMN model TEXT');
      } catch (_) {}
      try {
        await db.execute('ALTER TABLE groups ADD COLUMN reply_style TEXT');
      } catch (_) {}
      try {
        await db.execute('ALTER TABLE groups ADD COLUMN last_activity INTEGER');
      } catch (_) {}
    }
    if (oldV < 6) {
      try {
        await db.execute('ALTER TABLE groups ADD COLUMN auto_memory_every INTEGER');
      } catch (_) {}
    }
    if (oldV < 7) {
      try {
        await db.execute('ALTER TABLE groups ADD COLUMN worldbook_ids TEXT');
      } catch (_) {}
      try {
        // 世界书改为全局管理：丢弃旧的“按角色/群单独存”的条目，全局池从空白开始
        await db.delete('worldbook', where: 'character_id IS NOT NULL');
      } catch (_) {}
    }
    if (oldV < 8) {
      for (final col in [
        'scenario TEXT', 'example_dialogue TEXT', 'creator_notes TEXT',
        'system_prompt TEXT', 'post_history_instructions TEXT', 'alt_greetings TEXT',
        'tags TEXT', 'creator TEXT', 'character_version TEXT', 'extensions TEXT',
      ]) {
        try {
          await db.execute('ALTER TABLE characters ADD COLUMN $col');
        } catch (_) {}
      }
      try {
        await db.execute('ALTER TABLE groups ADD COLUMN memory_mode TEXT');
      } catch (_) {}
    }
    if (oldV < 9) {
      // 消息附件元数据（图片宽高等）
      try {
        await db.execute('ALTER TABLE messages ADD COLUMN meta TEXT');
      } catch (_) {}
      // 记忆压缩：kind=normal/summary；summary_of 记录来源记忆 id
      try {
        await db.execute('ALTER TABLE memories ADD COLUMN kind TEXT');
      } catch (_) {}
      try {
        await db.execute('ALTER TABLE memories ADD COLUMN summary_of TEXT');
      } catch (_) {}
    }
    if (oldV < 11) await _createMemoryBackups(db);
    if (oldV < 12) await _memoryV12(db);
    if (oldV < 10) {
      // 性能：长会话下的消息/记忆查询索引
      await _createIndexes(db);
    }
  }

  Future<void> saveSettings(AppSettings s) async {
    final d = await db;
    await d.insert('settings', {'key': 'app', 'value': jsonEncode(s.toMap())},
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<AppSettings> loadSettings() async {
    final d = await db;
    final r = await d.query('settings', where: 'key = ?', whereArgs: ['app']);
    if (r.isEmpty) return AppSettings();
    return AppSettings.fromMap(jsonDecode(r.first['value'] as String) as Map<String, dynamic>);
  }

  // ---------------- Providers ----------------
  Future<List<ProviderConfig>> getProviders() async {
    final d = await db;
    final rows = await d.query('providers', orderBy: 'is_default DESC, name ASC');
    return rows.map(ProviderConfig.fromMap).toList();
  }

  Future<void> upsertProvider(ProviderConfig c) async {
    final d = await db;
    await d.insert('providers', c.toMap(), conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<void> deleteProvider(String id) async {
    final d = await db;
    await d.delete('providers', where: 'id = ?', whereArgs: [id]);
  }

  Future<void> setDefaultProvider(String id) async {
    final d = await db;
    await d.rawUpdate('UPDATE providers SET is_default = 0');
    await d.rawUpdate('UPDATE providers SET is_default = 1 WHERE id = ?', [id]);
  }

  Future<ProviderConfig?> getProvider(String id) async {
    final d = await db;
    final rows = await d.query('providers', where: 'id = ?', whereArgs: [id], limit: 1);
    if (rows.isEmpty) return null;
    return ProviderConfig.fromMap(rows.first);
  }

  Future<ProviderConfig?> getDefaultProvider() async {
    final d = await db;
    final rows = await d.query('providers', where: 'is_default = 1', limit: 1);
    if (rows.isEmpty) return null;
    return ProviderConfig.fromMap(rows.first);
  }

  // ---------------- Characters ----------------
  Future<List<Character>> getCharacters() async {
    final d = await db;
    final rows = await d.query('characters', orderBy: 'created_at ASC');
    return rows.map(Character.fromMap).toList();
  }

  Future<Character?> getCharacter(String id) async {
    final d = await db;
    final rows = await d.query('characters', where: 'id = ?', whereArgs: [id], limit: 1);
    if (rows.isEmpty) return null;
    return Character.fromMap(rows.first);
  }

  Future<void> upsertCharacter(Character c) async {
    final d = await db;
    await d.insert('characters', c.toMap(), conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// 完整克隆角色：拷贝角色 + 会话 + 消息 + 记忆（复制到新 id，名字加"副本"）。
  Future<void> cloneCharacterFull(Character c, String newId, bool includeHistory) async {
    final d = await db;
    await d.transaction((txn) async {
      await txn.insert('characters', c.copyWith(id: newId, name: '${c.name} 副本', lastActivity: DateTime.now().millisecondsSinceEpoch).toMap(),
          conflictAlgorithm: ConflictAlgorithm.replace);
      if (!includeHistory) return;
      final sessions = await txn.query('sessions', where: 'character_id = ?', whereArgs: [c.id]);
      for (final s in sessions) {
        final nid = '${newId}_${s['id']}';
        await txn.insert('sessions', {
          'id': nid,
          'character_id': newId,
          'title': s['title'],
          'created_at': s['created_at'],
          'updated_at': s['updated_at'],
        }, conflictAlgorithm: ConflictAlgorithm.replace);
        final msgs = await txn.query('messages', where: 'session_id = ?', whereArgs: [s['id']]);
        for (final m in msgs) {
          await txn.insert('messages', {
            'id': '${nid}_${m['id']}',
            'session_id': nid,
            'group_id': m['group_id'],
            'role': m['role'],
            'content': m['content'],
            'reasoning': m['reasoning'],
            'sender_id': m['sender_id'],
            'created_at': m['created_at'],
            'meta': m['meta'], // 附件（图片等）不能丢，否则克隆后图片变空白
          }, conflictAlgorithm: ConflictAlgorithm.ignore);
        }
      }
      final mems = await txn.query('memories', where: 'character_id = ?', whereArgs: [c.id]);
      for (final m in mems) {
        await txn.insert('memories', {
          'id': '${newId}_${m['id']}',
          'character_id': newId,
          'content': m['content'],
          'pinned': m['pinned'],
          'created_at': m['created_at'],
          'kind': m['kind'],
          for (final k in ['event_at','original_event_at','updated_at','locked','origin']) k: m[k],
          // summary_of 指向原记忆 id，克隆后已失效，故意不复制
        }, conflictAlgorithm: ConflictAlgorithm.ignore);
      }
    });
  }

  /// 完整克隆群聊：拷贝群 + 消息 + 群记忆（复制到新 id）。
  Future<void> cloneGroupFull(ChatGroup g, String newId, bool includeHistory) async {
    final d = await db;
    await d.transaction((txn) async {
      await txn.insert('groups', g.copyWith(id: newId, name: '${g.name} 副本', lastActivity: DateTime.now().millisecondsSinceEpoch).toMap(),
          conflictAlgorithm: ConflictAlgorithm.replace);
      if (!includeHistory) return;
      final msgs = await txn.query('messages', where: 'group_id = ?', whereArgs: [g.id]);
      for (final m in msgs) {
        await txn.insert('messages', {
          'id': '${newId}_${m['id']}',
          'session_id': m['session_id'],
          'group_id': newId,
          'role': m['role'],
          'content': m['content'],
          'reasoning': m['reasoning'],
          'sender_id': m['sender_id'],
          'created_at': m['created_at'],
          'meta': m['meta'], // 附件不能丢
        }, conflictAlgorithm: ConflictAlgorithm.ignore);
      }
      final mems = await txn.query('memories', where: 'character_id = ?', whereArgs: ['group_${g.id}']);
      for (final m in mems) {
        await txn.insert('memories', {
          'id': '${newId}_${m['id']}',
          'character_id': 'group_$newId',
          'content': m['content'],
          'pinned': m['pinned'],
          'created_at': m['created_at'],
          'kind': m['kind'],
          for (final k in ['event_at','original_event_at','updated_at','locked','origin']) k: m[k],
        }, conflictAlgorithm: ConflictAlgorithm.ignore);
      }
      // 角色独立记忆（separate 模式存于 group_<id>_char_<cid>）
      final prefix = 'group_${g.id}_char_';
      final sep = await txn.query('memories',
          where: 'substr(character_id, 1, ?) = ?', whereArgs: [prefix.length, prefix]);
      for (final m in sep) {
        final owner = m['character_id'] as String;
        final cid = owner.substring(prefix.length);
        await txn.insert('memories', {
          'id': '${newId}_${m['id']}',
          'character_id': 'group_${newId}_char_$cid',
          'content': m['content'],
          'pinned': m['pinned'],
          'created_at': m['created_at'],
          'kind': m['kind'],
          for (final k in ['event_at','original_event_at','updated_at','locked','origin']) k: m[k],
        }, conflictAlgorithm: ConflictAlgorithm.ignore);
      }
    });
  }

  Future<void> deleteCharacter(String id) async {
    _memoryDataRevision++;
    final d = await db;
    await d.transaction((txn) async {
      final groups = await txn.query('groups');
      for (final row in groups) {
        final g = ChatGroup.fromMap(row);
        if (g.memberIds.contains(id)) {
          await txn.update(
            'groups',
            {'member_ids': jsonEncode(g.memberIds.where((e) => e != id).toList())},
            where: 'id = ?', whereArgs: [g.id],
          );
        }
        // 用实际群 ID 精确匹配，也清理已退出该群的角色记忆。
        await txn.delete('memories', where: 'character_id = ?',
            whereArgs: ['group_${g.id}_char_$id']);
        await txn.delete('memory_backups', where: 'owner = ?', whereArgs: ['group_${g.id}_char_$id']);
      }
      await txn.rawDelete('DELETE FROM messages WHERE session_id IN (SELECT id FROM sessions WHERE character_id = ?)', [id]);
      await txn.delete('sessions', where: 'character_id = ?', whereArgs: [id]);
      await txn.delete('messages', where: 'sender_id = ?', whereArgs: [id]);
      await txn.delete('memories', where: 'character_id = ?', whereArgs: [id]);
      await txn.delete('memory_backups', where: 'owner = ?', whereArgs: [id]);
      await txn.delete('worldbook', where: 'character_id = ?', whereArgs: [id]);
      await txn.delete('characters', where: 'id = ?', whereArgs: [id]);
    });
  }

  // ---------------- Sessions ----------------
  Future<List<ChatSession>> getSessionsForCharacter(String characterId) async {
    final d = await db;
    final rows = await d.query('sessions',
        where: 'character_id = ?', whereArgs: [characterId], orderBy: 'updated_at DESC');
    return rows.map(ChatSession.fromMap).toList();
  }

  Future<ChatSession?> getSession(String id) async {
    final d = await db;
    final rows = await d.query('sessions', where: 'id = ?', whereArgs: [id], limit: 1);
    if (rows.isEmpty) return null;
    return ChatSession.fromMap(rows.first);
  }

  Future<void> upsertSession(ChatSession s) async {
    final d = await db;
    await d.insert('sessions', s.toMap(), conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<void> deleteSession(String id) async {
    final d = await db;
    await d.delete('messages', where: 'session_id = ?', whereArgs: [id]);
    await d.delete('sessions', where: 'id = ?', whereArgs: [id]);
  }

  // ---------------- Messages ----------------
  // 注意：排序必须与分页切片一致（created_at, rowid），
  // 否则同一毫秒内的多条消息顺序不同，会导致查找定位的索引偏移。
  Future<List<ChatMessage>> getMessages(String sessionId, {int? limit}) =>
      _readMessages('session_id', sessionId, limit);

  Future<List<ChatMessage>> getGroupMessages(String groupId, {int? limit}) =>
      _readMessages('group_id', groupId, limit);

  Future<List<ChatMessage>> _readMessages(String column, String id, int? limit) async {
    final d = await db;
    final rows = await d.query('messages',
      where: limit == null ? '$column = ?' : "$column = ? AND role IN ('user', 'assistant')",
      whereArgs: [id], orderBy: limit == null ? 'created_at ASC, rowid ASC' : 'created_at DESC, rowid DESC',
      limit: limit);
    return (limit == null ? rows : rows.reversed).map(ChatMessage.fromMap).toList();
  }

  // ---- 分页（窗口加载）----

  Future<int> countMessagesForSession(String sessionId) async {
    final d = await db;
    final r = await d.rawQuery(
        'SELECT COUNT(*) c FROM messages WHERE session_id = ?', [sessionId]);
    return Sqflite.firstIntValue(r) ?? 0;
  }

  Future<int> countMessagesForGroup(String groupId) async {
    final d = await db;
    final r = await d
        .rawQuery('SELECT COUNT(*) c FROM messages WHERE group_id = ?', [groupId]);
    return Sqflite.firstIntValue(r) ?? 0;
  }

  /// 角色回复条数（用于自动记忆计数，不受窗口加载影响）
  Future<int> countAssistantForSession(String sessionId) async {
    final d = await db;
    final r = await d.rawQuery(
        "SELECT COUNT(*) c FROM messages WHERE session_id = ? AND role = 'assistant'",
        [sessionId]);
    return Sqflite.firstIntValue(r) ?? 0;
  }

  Future<int> countAssistantForGroup(String groupId) async {
    final d = await db;
    final r = await d.rawQuery(
        "SELECT COUNT(*) c FROM messages WHERE group_id = ? AND role = 'assistant'",
        [groupId]);
    return Sqflite.firstIntValue(r) ?? 0;
  }

  Future<List<ChatMessage>> messageSliceForSession(String sessionId, int offset, int limit) async {
    final d = await db;
    final rows = await d.query('messages',
        where: 'session_id = ?',
        whereArgs: [sessionId],
        orderBy: 'created_at ASC, rowid ASC',
        offset: offset,
        limit: limit);
    return rows.map(ChatMessage.fromMap).toList();
  }

  Future<List<ChatMessage>> messageSliceForGroup(String groupId, int offset, int limit) async {
    final d = await db;
    final rows = await d.query('messages',
        where: 'group_id = ?',
        whereArgs: [groupId],
        orderBy: 'created_at ASC, rowid ASC',
        offset: offset,
        limit: limit);
    return rows.map(ChatMessage.fromMap).toList();
  }

  /// 按分页的 SQL 排序定位；不存在或属于其他聊天时返回 null。
  Future<int?> indexOfMessageForSession(String sessionId, String messageId) =>
      _indexOfMessage('session_id', sessionId, messageId);

  Future<int?> indexOfMessageForGroup(String groupId, String messageId) =>
      _indexOfMessage('group_id', groupId, messageId);

  Future<int?> _indexOfMessage(String scope, String scopeId, String messageId) async {
    final d = await db;
    final rows = await d.rawQuery('''
      SELECT (SELECT COUNT(*) FROM messages AS prior
        WHERE prior.$scope = target.$scope
          AND (prior.created_at < target.created_at
            OR (prior.created_at = target.created_at AND prior.rowid < target.rowid))) AS position
      FROM messages AS target WHERE target.id = ? AND target.$scope = ?
    ''', [messageId, scopeId]);
    return rows.isEmpty ? null : rows.first['position'] as int;
  }

  Future<ChatMessage?> getMessage(String id) async {
    final d = await db;
    final rows = await d.query('messages', where: 'id = ?', whereArgs: [id], limit: 1);
    if (rows.isEmpty) return null;
    return ChatMessage.fromMap(rows.first);
  }

  Future<void> insertMessage(ChatMessage m) async {
    final d = await db;
    await d.insert('messages', m.toMap(), conflictAlgorithm: ConflictAlgorithm.ignore);
    final t = DateTime.now().millisecondsSinceEpoch;
    if (m.sessionId != null) {
      await d.update('sessions', {'updated_at': t}, where: 'id = ?', whereArgs: [m.sessionId]);
      final sess = await d.query('sessions', where: 'id = ?', whereArgs: [m.sessionId], limit: 1);
      if (sess.isNotEmpty) {
        await d.update('characters', {'last_activity': t},
            where: 'id = ?', whereArgs: [sess.first['character_id']]);
      }
    }
    if (m.groupId != null) {
      await d.update('groups', {'updated_at': t, 'last_activity': t},
          where: 'id = ?', whereArgs: [m.groupId]);
    }
  }

  Future<void> updateMessageContent(String id, String content) async {
    final d = await db;
    await d.update('messages', {'content': content}, where: 'id = ?', whereArgs: [id]);
  }

  /// 只替换仍未被删除或改动的原回复，保留原 ID、时间和位置。
  Future<bool> replaceAssistantReply(ChatMessage original, String content, String reasoning) async {
    if (original.role != 'assistant' || content.trim().isEmpty) return false;
    final d = await db;
    final count = await d.update('messages', {'content': content, 'reasoning': reasoning},
      where: "id = ? AND role = 'assistant' AND content IS ? AND COALESCE(reasoning, '') = ?",
      whereArgs: [original.id, original.content, original.reasoning]);
    return count == 1;
  }

  /// 某角色最近一条消息内容
  Future<String> lastMessageForCharacter(String characterId) async {
    final d = await db;
    final rows = await d.rawQuery('''
      SELECT content FROM messages
      WHERE session_id IN (SELECT id FROM sessions WHERE character_id = ?)
      ORDER BY created_at DESC LIMIT 1
    ''', [characterId]);
    return rows.isEmpty ? '' : (rows.first['content'] as String? ?? '');
  }

  /// 某群聊最近一条消息内容
  Future<String> lastMessageForGroup(String groupId) async {
    final d = await db;
    final rows = await d.rawQuery(
        'SELECT content FROM messages WHERE group_id = ? ORDER BY created_at DESC LIMIT 1', [groupId]);
    return rows.isEmpty ? '' : (rows.first['content'] as String? ?? '');
  }

  /// 某角色最近一条消息的创建时间（ms），无则 0
  Future<int> lastMessageTimeForCharacter(String characterId) async {
    final d = await db;
    final rows = await d.rawQuery('''
      SELECT created_at FROM messages
      WHERE session_id IN (SELECT id FROM sessions WHERE character_id = ?)
      ORDER BY created_at DESC LIMIT 1
    ''', [characterId]);
    return rows.isEmpty ? 0 : (rows.first['created_at'] as int? ?? 0);
  }

  /// 某群聊最近一条消息的创建时间（ms），无则 0
  Future<int> lastMessageTimeForGroup(String groupId) async {
    final d = await db;
    final rows = await d.rawQuery(
        'SELECT created_at FROM messages WHERE group_id = ? ORDER BY created_at DESC LIMIT 1', [groupId]);
    return rows.isEmpty ? 0 : (rows.first['created_at'] as int? ?? 0);
  }

  Future<void> deleteMessage(String id) async {
    final d = await db;
    await d.delete('messages', where: 'id = ?', whereArgs: [id]);
  }

  /// 删除某会话/群聊中 created_at 之后（含）的所有消息，返回被删条数。
  Future<int> deleteMessagesFrom(String? sessionId, String? groupId, int cutoff) async {
    final d = await db;
    final t = await d.transaction((txn) async {
      final n = await txn.delete(
        'messages',
        where: sessionId != null
            ? 'session_id = ? AND created_at >= ?'
            : 'group_id = ? AND created_at >= ?',
        whereArgs: sessionId != null ? [sessionId, cutoff] : [groupId, cutoff],
      );
      return n;
    });
    return t;
  }

  /// 删除某用户（角色/群标识）下的记忆。
  /// [fromMs] 非空时只删该时间点之后产生的记忆（用于"删除从这里开始的消息"），
  /// 并且跳过置顶记忆——置顶是用户明确要长期保留的规则。
  Future<void> deleteMemoriesFor(String ownerId, {int? fromMs}) async {
    _memoryDataRevision++;
    final d = await db;
    await d.transaction((txn) async {
      if (fromMs == null) {
        await txn.delete('memories', where: 'character_id = ?', whereArgs: [ownerId]);
      } else {
        await txn.delete('memories',
            where: 'character_id = ? AND created_at >= ? AND pinned = 0 AND COALESCE(locked,0)=0',
            whereArgs: [ownerId, fromMs]);
      }
      await txn.delete('memory_backups', where: 'owner = ?', whereArgs: [ownerId]);
    });
  }

  /// 关键词搜索（SQL 侧过滤，避免把整段会话读进内存）。
  /// 多个关键词之间是"任一命中"。
  Future<List<ChatMessage>> searchMessages({
    String? sessionId,
    String? groupId,
    required List<String> words,
    int limit = 500,
  }) async {
    if (words.isEmpty) return const [];
    final d = await db;
    final keys = sessionId != null ? 'session_id = ?' : 'group_id = ?';
    final keyArg = sessionId ?? groupId ?? '';
    // 关键词里的 % 和 _ 是 LIKE 的通配符：搜 "50%" 会被当成"以 50 开头"，
    // 搜 "_" 更是能匹配一切。这里转义掉，让它们按字面意思匹配。
    String esc(String w) => w.replaceAllMapped(RegExp(r'[\\%_]'), (m) => '\\${m[0]}');
    final like = words.map((_) => "content LIKE ? ESCAPE '\\'").join(' OR ');
    final args = <Object?>[keyArg, ...words.map((w) => '%${esc(w)}%'), limit];
    final rows = await d.rawQuery('''
      SELECT * FROM messages
      WHERE $keys AND ($like)
      ORDER BY created_at DESC, rowid DESC
      LIMIT ?
    ''', args);
    return rows.map(ChatMessage.fromMap).toList();
  }

  // ---------------- Groups ----------------
  Future<List<ChatGroup>> getGroups() async {
    final d = await db;
    final rows = await d.query('groups', orderBy: 'created_at ASC');
    return rows.map(ChatGroup.fromMap).toList();
  }

  Future<ChatGroup?> getGroup(String id) async {
    final d = await db;
    final rows = await d.query('groups', where: 'id = ?', whereArgs: [id], limit: 1);
    if (rows.isEmpty) return null;
    return ChatGroup.fromMap(rows.first);
  }

  Future<void> upsertGroup(ChatGroup g) async {
    final d = await db;
    await d.insert('groups', g.toMap(), conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<void> deleteGroup(String id) async {
    _memoryDataRevision++;
    final d = await db;
    final prefix = 'group_${id}_char_';
    await d.transaction((txn) async {
      await txn.delete('messages', where: 'group_id = ?', whereArgs: [id]);
      await txn.delete('memories', where: 'character_id = ? OR substr(character_id, 1, ?) = ?',
        whereArgs: ['group_$id', prefix.length, prefix]);
      await txn.delete('memory_backups', where: 'owner = ? OR substr(owner, 1, ?) = ?',
        whereArgs: ['group_$id', prefix.length, prefix]);
      await txn.delete('groups', where: 'id = ?', whereArgs: [id]);
    });
  }

  // ---------------- Memories ----------------
  Future<List<MemoryItem>> getMemories(String? characterId) async =>
      _readMemories(await db, characterId);

  Future<List<MemoryItem>> _readMemories(DatabaseExecutor db, String? owner) async {
    final rows = await db.query('memories',
      where: owner == null ? 'character_id IS NULL' : 'character_id = ?',
      whereArgs: owner == null ? null : [owner], orderBy: 'created_at ASC, id ASC');
    return rows.map(MemoryItem.fromMap).toList();
  }

  String _snapshot(Iterable<MemoryItem> items) => jsonEncode(items.map((m) => m.toMap()).toList());

  bool _sameMemory(MemoryItem? a, MemoryItem? b) => jsonEncode(a?.toMap()) == jsonEncode(b?.toMap());

  List<MemoryItem> _decodeMemories(String raw) => (jsonDecode(raw) as List)
      .map((m) => MemoryItem.fromMap(Map<String, dynamic>.from(m as Map))).toList();

  Future<List<MemoryItem>> prepareMemoryBackup(String owner, String token) async {
    final d = await db;
    return d.transaction((txn) async {
      final items = await _readMemories(txn, owner);
      if (items.any((m) => !m.pinned)) {
        await txn.insert('memory_backups', {
          'owner': owner, 'slot': 'draft', 'saved_at': DateTime.now().millisecondsSinceEpoch,
          'snapshot': jsonEncode({'token': token, 'before': _snapshot(items)}),
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
      return items;
    });
  }

  Future<Map<String, Object?>?> _memoryBackup(DatabaseExecutor db, String owner, String slot) async {
    final rows = await db.query('memory_backups', where: 'owner = ? AND slot = ?',
        whereArgs: [owner, slot], limit: 1);
    return rows.firstOrNull;
  }

  Future<void> discardMemoryDraft(String owner, String token) async {
    final d = await db;
    await d.transaction((txn) async {
      final draft = await _memoryBackup(txn, owner, 'draft');
      if (draft != null && jsonDecode(draft['snapshot'] as String)['token'] == token) {
        await txn.delete('memory_backups', where: 'owner = ? AND slot = ?', whereArgs: [owner, 'draft']);
      }
    });
  }

  Future<bool> applyMemoryReview(
    String owner,
    String token,
    List<MemoryItem> after, {
    Map<String, String> stamps = const {},
    String action = 'AI 整理',
  }) async {
    final d = await db;
    return d.transaction((txn) async {
      final draft = await _memoryBackup(txn, owner, 'draft');
      if (draft == null) return false;
      final payload = jsonDecode(draft['snapshot'] as String) as Map;
      if (payload['token'] != token) return false;
      final current = await _readMemories(txn, owner);
      if (_snapshot(current) != payload['before']) return false;
      final originals = {for (final m in current) m.id: m};
      final results = {for (final m in after) m.id: m};
      if (results.length != after.length ||
          after.isEmpty ||
          after.any(
            (m) => m.characterId != owner || !originals.containsKey(m.id),
          ) ||
          current
              .where((m) => m.protected)
              .any((m) => !_sameMemory(m, results[m.id]))) {
        return false;
      }
      final changed = current
          .where((m) => !_sameMemory(m, results[m.id]))
          .toList();
      if (changed.isEmpty && stamps.isEmpty) return false;
      if (changed.isNotEmpty) {
        final replacements = changed
            .map((m) => results[m.id])
            .nonNulls
            .toList();
        final removed = {
          for (final m in changed)
            if (!results.containsKey(m.id)) m.id,
        };
        final revisions = <Map<String, Object?>>[];
        if (removed.isNotEmpty) {
          final rows = await txn.rawQuery(
            'SELECT memory_id, saved_at, action, snapshot FROM memory_history JOIN memories ON memories.id=memory_id WHERE character_id=? ORDER BY seq',
            [owner],
          );
          revisions.addAll(rows.where((r) => removed.contains(r['memory_id'])));
        }
        await txn.insert('memory_backups', {
          'owner': owner,
          'slot': 'rollback',
          'saved_at': DateTime.now().millisecondsSinceEpoch,
          'snapshot': jsonEncode({
            'before': _snapshot(changed),
            'after': _snapshot(replacements),
            'history': revisions,
          }),
        }, conflictAlgorithm: ConflictAlgorithm.replace);
        await _replaceMemoryRows(txn, changed, replacements, action);
      }
      final cache = txn.batch();
      for (final e in stamps.entries) {
        if (results.containsKey(e.key))
          cache.insert('memory_cache', {
            'memory_id': e.key,
            'stamp': e.value,
          }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
      await cache.commit(noResult: true);
      await txn.delete(
        'memory_backups',
        where: 'owner = ? AND slot = ?',
        whereArgs: [owner, 'draft'],
      );
      return true;
    });
  }

  Future<int?> memoryRollbackTime(String owner) async =>
      (await _memoryBackup(await db, owner, 'rollback'))?['saved_at'] as int?;

  /// Undo this operation alone. New items and edits to unrelated rows can be kept.
  Future<bool> rollbackMemoryReview(String owner) async {
    final d = await db;
    return d.transaction((txn) async {
      final backup = await _memoryBackup(txn, owner, 'rollback');
      if (backup == null) return false;
      final payload = jsonDecode(backup['snapshot'] as String) as Map;
      final before = _decodeMemories(payload['before'] as String);
      final after = _decodeMemories(payload['after'] as String);
      final results = {for (final m in after) m.id: m};
      final current = {
        for (final m in await _readMemories(txn, owner)) m.id: m,
      };
      if (before.any((m) => !_sameMemory(current[m.id], results[m.id])))
        return false;
      for (final m in before) {
        if (!current.containsKey(m.id) &&
            (await txn.query(
              'memories',
              where: 'id = ?',
              whereArgs: [m.id],
              limit: 1,
            )).isNotEmpty) {
          return false;
        }
      }
      await _replaceMemoryRows(txn, after, before, '撤销整理');
      final history = txn.batch();
      for (final v in (payload['history'] as List? ?? const [])) {
        history.insert('memory_history', Map<String, Object?>.from(v as Map));
      }
      await history.commit(noResult: true);
      await txn.delete(
        'memory_backups',
        where: 'owner = ? AND slot = ?',
        whereArgs: [owner, 'rollback'],
      );
      return true;
    });
  }

  Future<Map<String, String>> memoryStamps(String owner) async {
    final rows = await (await db).rawQuery(
      'SELECT memory_id, stamp FROM memory_cache JOIN memories ON id=memory_id WHERE character_id=?',
      [owner],
    );
    return {
      for (final row in rows)
        row['memory_id'] as String: row['stamp'] as String,
    };
  }

  Future<List<MemoryVersion>> history(String id) async {
    final rows = await (await db).query(
      'memory_history',
      where: 'memory_id=?',
      whereArgs: [id],
      orderBy: 'seq DESC',
      limit: 20,
    );
    return [
      for (final r in rows)
        MemoryVersion(
          MemoryItem.fromMap(jsonDecode(r['snapshot'] as String)),
          r['action'] as String,
          r['saved_at'] as int,
        ),
    ];
  }

  // Update surviving rows in place. A real deletion also purges local revisions.
  Future<void> _replaceMemoryRows(
    Transaction txn,
    List<MemoryItem> before,
    List<MemoryItem> after,
    String action,
  ) async {
    final old = {for (final m in before) m.id: m};
    final kept = after.map((m) => m.id).toSet();
    final batch = txn.batch();
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final m in before) {
      if (!kept.contains(m.id))
        batch.delete('memories', where: 'id=?', whereArgs: [m.id]);
    }
    for (final m in after) {
      final prior = old[m.id];
      if (prior == null) {
        batch.insert('memories', m.toMap());
      } else {
        if (_sameMemory(prior, m)) continue;
        batch.update(
          'memories',
          {
            'event_at': null,
            'original_event_at': null,
            'locked': 0,
            'origin': null,
            'updated_at': null,
            ...m.toMap(),
          },
          where: 'id=?',
          whereArgs: [m.id],
        );
      }
      final sources = m.summaryOf.isEmpty
          ? [if (prior != null) prior]
          : [
              for (final source in before)
                if (source.id == m.id ||
                    (!kept.contains(source.id) &&
                        m.summaryOf.contains(source.id)))
                  source,
            ];
      if (sources.isEmpty) continue;
      // For a new summary keep the facts it replaced. Existing rows keep their exact prior version.
      final snapshot =
          prior ??
          m.copyWith(content: sources.map((s) => s.content).join('\n'));
      batch.insert('memory_history', {
        'memory_id': m.id,
        'action': action,
        'saved_at': now,
        'snapshot': jsonEncode(snapshot.toMap()),
      });
      batch.rawDelete(
        'DELETE FROM memory_history WHERE memory_id=? AND seq NOT IN (SELECT seq FROM memory_history WHERE memory_id=? ORDER BY seq DESC LIMIT 20)',
        [m.id, m.id],
      );
    }
    await batch.commit(noResult: true);
  }

  Future<bool> editMemories(
    List<MemoryItem> before,
    List<MemoryItem> after,
    String action,
  ) async => await saveMemoryEdits(before, after, action) != null;

  /// Return the exact committed versions for subsequent edits without reloading
  /// the whole list. Null means that validation or the stale-write check failed.
  Future<List<MemoryItem>?> saveMemoryEdits(
    List<MemoryItem> before,
    List<MemoryItem> after,
    String action,
  ) async {
    if (before.isEmpty) return null;
    final owner = before.first.characterId;
    final ids = before.map((m) => m.id).toSet();
    if (ids.length != before.length ||
        after.map((m) => m.id).toSet().length != after.length ||
        after.any(
          (m) =>
              !ids.contains(m.id) ||
              m.characterId != owner ||
              m.content.trim().isEmpty,
        )) {
      return null;
    }
    final result = await (await db).transaction<List<MemoryItem>?>((txn) async {
      final rows = before.length == 1
          ? (await txn.query('memories', where: 'id=?', whereArgs: [before.single.id]))
              .map(MemoryItem.fromMap)
          : await _readMemories(txn, owner);
      final current = {for (final m in rows) m.id: m};
      if (before.any((m) => !_sameMemory(m, current[m.id]))) return null;
      final now = DateTime.now().millisecondsSinceEpoch;
      final saved = [
        for (final m in after)
          _sameMemory(current[m.id], m) ? m : m.copyWith(updatedAt: now),
      ];
      await _replaceMemoryRows(txn, before, saved, action);
      if (after.length < before.length && owner != null) {
        await _forgetBackups(txn, owner, ids);
      }
      return saved;
    });
    if (result != null && after.length < before.length) _memoryDataRevision++;
    return result;
  }

  Future<void> _forgetBackups(
    Transaction txn,
    String owner,
    Set<String> ids,
  ) async {
    for (final row in await txn.query(
      'memory_backups',
      where: 'owner=?',
      whereArgs: [owner],
    )) {
      final payload = jsonDecode(row['snapshot'] as String) as Map;
      if (_decodeMemories(payload['before'] as String)
          .any((m) => ids.contains(m.id))) {
        await txn.delete(
          'memory_backups',
          where: 'owner=? AND slot=?',
          whereArgs: [owner, row['slot']],
        );
      }
    }
  }

  Future<bool> compressMemoryRows(
    String? owner,
    List<MemoryItem> expected,
    List<MemoryItem> after,
  ) async {
    if (expected.isEmpty) return false;
    final d = await db;
    return d.transaction((txn) async {
      final current = {
        for (final m in await _readMemories(txn, owner)) m.id: m,
      };
      if (expected.any(
        (m) =>
            m.protected || m.eventAt != null || !_sameMemory(m, current[m.id]),
      ))
        return false;
      await _replaceMemoryRows(txn, expected, after, '自动压缩');
      if (owner != null)
        await _forgetBackups(txn, owner, expected.map((m) => m.id).toSet());
      return true;
    });
  }

  /// Return only the IDs actually inserted, in generation order.
  Future<List<String>> insertExtractedMemory(MemoryItem item, int dataRevision) async {
    final d = await db;
    return d.transaction<List<String>>((txn) async {
      if (dataRevision != _memoryDataRevision) return const [];
      final existing = await _readMemories(txn, item.characterId);
      final known = existing
          .expand((m) => [m.content, ...m.content.split('\n')])
          .map(memoryKey)
          .toSet();
      final inserted = <String>[];
      for (final text in item.content.split('\n').map((s) => s.trim())) {
        if (text.isEmpty || !known.add(memoryKey(text))) continue;
        final fact = item.copyWith(
          id: inserted.isEmpty ? item.id : '${item.id}_${inserted.length}',
          content: text,
          pinned: false,
          origin: 'ai',
        );
        await txn.insert('memories', fact.toMap());
        inserted.add(fact.id);
      }
      return inserted;
    });
  }

  int _memoryDataRevision = 0;
  int get memoryDataRevision => _memoryDataRevision;

  Future<void> upsertMemory(MemoryItem m) async {
    final d = await db;
    await d.transaction((txn) async {
      final rows = await txn.query(
        'memories',
        where: 'id=?',
        whereArgs: [m.id],
      );
      if (rows.isEmpty) {
        await txn.insert('memories', m.toMap());
      } else {
        final old = MemoryItem.fromMap(rows.single);
        if (old.characterId != m.characterId) throw StateError('记忆归属不符');
        await _replaceMemoryRows(
          txn,
          [old],
          [m.copyWith(updatedAt: DateTime.now().millisecondsSinceEpoch)],
          '手动修改',
        );
      }
    });
  }

  Future<void> deleteMemory(String id) async {
    final d = await db;
    final rows = await d.query('memories', where: 'id=?', whereArgs: [id]);
    if (rows.isNotEmpty)
      await editMemories([MemoryItem.fromMap(rows.first)], [], '删除');
  }

  /// 删除一批记忆（记忆压缩用，事务保证原子性）
  Future<void> deleteMemoriesByIds(List<String> ids, {List<MemoryItem> insert = const []}) async {
    if (ids.isEmpty && insert.isEmpty) return;
    final d = await db;
    await d.transaction((txn) async {
      for (final id in ids) {
        await txn.delete('memories', where: 'id = ?', whereArgs: [id]);
      }
      for (final m in insert) {
        await txn.insert('memories', m.toMap(), conflictAlgorithm: ConflictAlgorithm.replace);
      }
    });
  }

  // ---------------- Worldbook ----------------
  Future<List<WorldbookEntry>> getWorldbook(String? characterId) async {
    final d = await db;
    final rows = characterId == null
        ? await d.query('worldbook', where: 'character_id IS NULL', orderBy: 'created_at ASC')
        : await d.query('worldbook',
            where: 'character_id = ?', whereArgs: [characterId], orderBy: 'created_at ASC');
    return rows.map(WorldbookEntry.fromMap).toList();
  }

  Future<void> upsertWorldbook(WorldbookEntry w) async {
    final d = await db;
    await d.insert('worldbook', w.toMap(), conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<void> deleteWorldbook(String id) async {
    final d = await db;
    await d.delete('worldbook', where: 'id = ?', whereArgs: [id]);
  }

  // ---------------- Full export / import ----------------
  /// 从消息里提取图片路径：新的 meta 字段 + 旧格式的 ［图片：path］ 标记。
  static List<String> _imagePathsInMessage(Map<String, Object?> m) {
    final out = <String>[];
    final meta = m['meta'];
    if (meta is String && meta.isNotEmpty) {
      try {
        final list = jsonDecode(meta);
        if (list is List) {
          for (final a in list) {
            if (a is Map && (a['type'] ?? '') == 'image' && (a['path'] ?? '') is String) {
              final p = a['path'] as String;
              if (p.isNotEmpty) out.add(p);
            }
          }
        }
      } catch (_) {}
    }
    final content = m['content'];
    if (content is String && content.contains('［图片：')) {
      final re = RegExp(r'［图片：([^］]+)］');
      for (final match in re.allMatches(content)) {
        final p = match.group(1)?.trim() ?? '';
        if (p.isNotEmpty) out.add(p);
      }
    }
    return out;
  }

  /// 收集导出数据里引用的图片文件（头像/背景/聊天图片），base64 内嵌，便于换机迁移。
  Future<Map<String, String>> _collectAssets(
      List<Map<String, Object?>> chars,
      List<Map<String, Object?>> groups,
      List<Map<String, Object?>> settingsRows,
      List<Map<String, Object?>> messages) async {
    final paths = <String>{};
    void addPath(dynamic v) {
      if (v is String && v.isNotEmpty && !v.startsWith('asset:') && File(v).existsSync()) {
        paths.add(v);
      }
    }

    for (final c in chars) {
      addPath(c['avatar']);
      addPath(c['chat_background']);
    }
    for (final g in groups) {
      addPath(g['avatar']);
      addPath(g['background']);
    }
    for (final s in settingsRows) {
      final v = s['value'];
      if (v is String) {
        try {
          final m = jsonDecode(v);
          if (m is Map) {
            addPath(m['user_avatar']);
            addPath(m['chat_background']);
          }
        } catch (_) {}
      }
    }
    // 聊天记录里的图片
    for (final m in messages) {
      for (final p in _imagePathsInMessage(m)) {
        addPath(p);
      }
    }
    // base64 会让体积膨胀 1/3，图片多时容易 OOM。
    // 单张超过 8MB 或总量超过 80MB 就跳过（聊天图片本来就有压缩副本）。
    const singleLimit = 8 * 1024 * 1024;
    const totalLimit = 80 * 1024 * 1024;
    final out = <String, String>{};
    var total = 0;
    for (final p in paths) {
      try {
        final f = File(p);
        final len = await f.length();
        if (len > singleLimit) continue;
        if (total + len > totalLimit) continue;
        final bytes = await f.readAsBytes();
        out[p] = base64Encode(bytes);
        total += len;
      } catch (_) {}
    }
    return out;
  }

  /// 导出全部数据。
  ///
  /// [includeProviders] 为 false 时不写入 providers 表（即不导出接口地址/密钥），
  /// 同时清掉设置里的默认接口指向，避免导入后引用一个不存在的接口。
  /// 头像、角色聊天背景、群聊背景、全局聊天背景和聊天记录里的图片都会以
  /// base64 内嵌在 assets 里，换机后可完整还原。
  Future<Map<String, dynamic>> exportAll({bool includeProviders = true}) async {
    final d = await db;
    final chars = await d.query('characters');
    final groups = await d.query('groups');
    var settingsRows = await d.query('settings');
    final messages = await d.query('messages');
    Map<String, String> assets = {};
    try {
      assets = await _collectAssets(chars, groups, settingsRows, messages);
    } catch (_) {}
    final data = <String, dynamic>{
      'app': 'mostaron',
      'version': 5, // v5: 可选择不导出接口配置
      'providers_included': includeProviders,
      'settings': settingsRows,
      'characters': chars,
      'sessions': await d.query('sessions'),
      'messages': messages,
      'groups': groups,
      'memories': await d.query('memories'),
      'worldbook': await d.query('worldbook'),
      'assets': assets,
    };
    if (includeProviders) {
      data['providers'] = await d.query('providers');
    } else {
      data['settings'] = _stripDefaultProvider(settingsRows);
    }
    return data;
  }

  /// 把 settings 行里的默认接口指向清空（仅用于不导出接口配置的备份）。
  List<Map<String, Object?>> _stripDefaultProvider(List<Map<String, Object?>> rows) {
    return rows.map((r) {
      if ((r['key'] ?? '').toString() != 'app') return r;
      final raw = r['value'];
      if (raw is! String) return r;
      try {
        final obj = jsonDecode(raw);
        if (obj is! Map) return r;
        final m = Map<String, dynamic>.from(obj);
        m['default_provider_id'] = '';
        return <String, Object?>{...r, 'value': jsonEncode(m)};
      } catch (_) {
        return r;
      }
    }).toList();
  }

  Future<void> importAll(Map<String, dynamic> data) async {
    final d = await db;
    // 1) 还原内嵌图片（旧版本备份没有 assets，跳过即兼容）
    final pathMap = <String, String>{};
    final assets = data['assets'];
    if (assets is Map) {
      final dir = await getApplicationDocumentsDirectory();
      var n = 0;
      for (final entry in assets.entries) {
        final oldPath = entry.key.toString();
        final b64 = entry.value;
        if (b64 is! String || b64.isEmpty) continue;
        try {
          final bytes = base64Decode(b64);
          var ext = oldPath.split('.').last;
          if (ext.length > 5 || ext.contains('/') || ext.contains('\\')) ext = 'png';
          final newPath = '${dir.path}/restored_${DateTime.now().microsecondsSinceEpoch}_${n++}.$ext';
          await File(newPath).writeAsBytes(bytes, flush: true);
          pathMap[oldPath] = newPath;
        } catch (_) {}
      }
    }

    String remap(dynamic v) {
      if (v is String && pathMap.containsKey(v)) return pathMap[v]!;
      return v is String ? v : '';
    }

    // 2) 插入数据表：业务数据同 id 跳过；应用设置必须覆盖，否则本机已有 settings 行时
    // 导入的主题、字体、人设等会被静默忽略。不含接口配置的备份要保留本机默认接口。
    final providersIncluded = data['providers_included'] == true ||
        (data['providers_included'] == null && data['providers'] is List);
    final localDefaultProviderId =
        providersIncluded ? '' : (await loadSettings()).defaultProviderId;
    final insertedIds = <String, Set<String>>{};
    final tables = ['settings', 'providers', 'characters', 'sessions', 'messages', 'groups', 'memories', 'worldbook'];
    for (final t in tables) {
      final rows = data[t];
      if (rows is List) {
        for (final r in rows) {
          try {
            final row = Map<String, dynamic>.from(r as Map);
            if(t=='memories' && row['created_at']==0) {
              final id=row['id'];
              if(id is String && RegExp(r'^[1-4]\d{15}$').hasMatch(id) && int.parse(id)<=4102444800000000){
                row['created_at']=int.parse(id)~/1000;
                row['origin']='manual';
              }
            }
            if (t == 'settings' && !providersIncluded && (row['key'] ?? '') == 'app') {
              final raw = row['value'];
              if (raw is String) {
                final obj = jsonDecode(raw);
                if (obj is Map) {
                  final settings = Map<String, dynamic>.from(obj);
                  settings['default_provider_id'] = localDefaultProviderId;
                  row['value'] = jsonEncode(settings);
                }
              }
            }
            final id = await d.insert(t, row,
                conflictAlgorithm: t == 'settings'
                    ? ConflictAlgorithm.replace
                    : ConflictAlgorithm.ignore);
            if (id != 0) {
              // settings 表主键是 key，其余表主键是 id
              final pk = t == 'settings' ? (row['key'] ?? '').toString() : (row['id'] ?? '').toString();
              (insertedIds[t] ??= <String>{}).add(pk);
            }
          } catch (_) {}
        }
      }
    }

    // 3) 对本次新导入的行，把旧图片路径替换为还原后的新路径
    if (pathMap.isNotEmpty) {
      for (final c in (data['characters'] as List? ?? const [])) {
        try {
          final m = c as Map<String, dynamic>;
          final id = (m['id'] ?? '').toString();
          if (!(insertedIds['characters']?.contains(id) ?? false)) continue;
          await d.update('characters', {
            'avatar': remap(m['avatar']),
            'chat_background': remap(m['chat_background']),
          }, where: 'id = ?', whereArgs: [id]);
        } catch (_) {}
      }
      for (final g in (data['groups'] as List? ?? const [])) {
        try {
          final m = g as Map<String, dynamic>;
          final id = (m['id'] ?? '').toString();
          if (!(insertedIds['groups']?.contains(id) ?? false)) continue;
          await d.update('groups', {
            'avatar': remap(m['avatar']),
            'background': remap(m['background']),
          }, where: 'id = ?', whereArgs: [id]);
        } catch (_) {}
      }
      for (final s in (data['settings'] as List? ?? const [])) {
        try {
          final m = s as Map<String, dynamic>;
          final key = (m['key'] ?? '').toString();
          if (!(insertedIds['settings']?.contains(key) ?? false)) continue;
          final raw = m['value'];
          if (raw is! String) continue;
          final obj = jsonDecode(raw);
          if (obj is! Map) continue;
          final map = Map<String, dynamic>.from(obj);
          if (pathMap.containsKey(map['user_avatar'])) map['user_avatar'] = pathMap[map['user_avatar']];
          if (pathMap.containsKey(map['chat_background'])) map['chat_background'] = pathMap[map['chat_background']];
          // 此循环读取的是原始备份，需再次保留本机默认接口，避免被清空的备份值覆盖。
          if (!providersIncluded && key == 'app') {
            map['default_provider_id'] = localDefaultProviderId;
          }
          await d.update('settings', {'value': jsonEncode(map)},
              where: 'key = ?', whereArgs: [key]);
        } catch (_) {}
      }
      // 消息里的图片：meta 字段 + 旧格式 ［图片：path］ 标记
      String remapText(String s) {
        for (final e in pathMap.entries) {
          s = s.replaceAll(e.key, e.value);
        }
        return s;
      }

      for (final msg in (data['messages'] as List? ?? const [])) {
        try {
          final m = msg as Map<String, dynamic>;
          final id = (m['id'] ?? '').toString();
          if (!(insertedIds['messages']?.contains(id) ?? false)) continue;

          // meta
          var newMeta = m['meta'];
          final rawMeta = m['meta'];
          if (rawMeta is String && rawMeta.isNotEmpty) {
            try {
              final list = jsonDecode(rawMeta);
              if (list is List) {
                final outList = <Map<String, dynamic>>[];
                for (final a in list) {
                  if (a is Map) {
                    final am = Map<String, dynamic>.from(a);
                    final p = am['path']?.toString() ?? '';
                    if (pathMap.containsKey(p)) am['path'] = pathMap[p];
                    outList.add(am);
                  }
                }
                newMeta = jsonEncode(outList);
              }
            } catch (_) {}
          }
          // 旧标记
          final content = m['content']?.toString() ?? '';
          final newContent = pathMap.isEmpty ? content : remapText(content);

          await d.update('messages', {
            'meta': newMeta,
            'content': newContent,
          }, where: 'id = ?', whereArgs: [id]);
        } catch (_) {}
      }
    }
  }
}
