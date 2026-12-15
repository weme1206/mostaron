import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mostaron/src/data/db.dart';
import 'package:mostaron/src/models/models.dart';
import 'package:mostaron/src/services/memory_helper.dart';
import 'package:mostaron/src/services/memory_review.dart';
import 'package:mostaron/src/state/app_state.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

MemoryItem item(
  String id,
  String text,
  int date, {
  bool pinned = false,
  String owner = 'c',
}) => MemoryItem(
  id: id,
  characterId: owner,
  content: text,
  createdAt: date,
  pinned: pinned,
);

Map<String, dynamic> payload(List<Map<String, dynamic>> messages) =>
    jsonDecode(messages.last['content'] as String) as Map<String, dynamic>;

Map<String, dynamic> proposal(
  List<dynamic> ids,
  String text, {
  String? ref,
  bool conflict = false,
}) => {'ids': ids, 'text': text, 'ref': ref, 'conflict': conflict};

typedef Handler =
    FutureOr<String> Function(
      Map<String, dynamic> json,
      int call,
      List<Map<String, dynamic>> messages,
    );

String rewriteAll(Map<String, dynamic> json, String Function(String) convert) =>
    jsonEncode([
      for (final row in json['待改写'] as List)
        {'id': row['id'], 'text': convert(row['原文'] as String)},
    ]);

MemoryCall fakeModel({Handler? rewrite, Handler? merge}) {
  var r = 0;
  var m = 0;
  return (messages) async {
    final prior = messages.length >= 3
        ? jsonDecode(messages[messages.length - 2]['content'] as String)
        : jsonDecode(messages.last['content'] as String);
    if (prior is Map && prior.containsKey('待改写')) {
      r++;
      final json = Map<String, dynamic>.from(prior);
      if (rewrite == null) return rewriteAll(json, (s) => s);
      return await rewrite(json, r, messages);
    }
    if (prior is Map && prior.containsKey('本批')) {
      m++;
      final json = Map<String, dynamic>.from(prior);
      if (merge == null) return '[]';
      return await merge(json, m, messages);
    }
    throw StateError('unexpected payload');
  };
}

void main() {
  late AppDatabase db;
  late AppState state;
  late MemoryAI ai;
  setUp(() async {
    sqfliteFfiInit();
    db = AppDatabase.withDatabaseFactory(
      databaseFactoryFfi,
      inMemoryDatabasePath,
    );
    state = AppState(database: db);
    state.characters = [
      Character(
        id: 'c',
        name: '林',
        persona: '摄影师',
        personality: '细心',
        userName: '阿宁',
        userRelation: '同事',
        providerId: 'p',
      ),
      Character(id: 'd', name: '林', persona: '另一角色的设定'),
    ];
    state.providers = [
      ProviderConfig(
        id: 'p',
        name: '测试',
        baseUrl: 'http://localhost',
        apiKey: '',
        model: '私聊模型',
      ),
      ProviderConfig(
        id: 'g',
        name: '群聊',
        baseUrl: 'http://localhost',
        apiKey: '',
        model: '群聊模型',
      ),
    ];
    ai = state.memoryAI('c')!;
  });
  tearDown(() async {
    state.dispose();
    await (await db.db).close();
  });

  MemoryAI configureGroup(String mode, {String? owner, String? member}) {
    state.groups = [
      ChatGroup(
        id: 'group_test',
        name: '摄影组',
        memberIds: ['c', 'd'],
        userName: '群内名字',
        userRelation: '群内关系',
        providerId: 'g',
        memoryMode: mode,
      ),
    ];
    return state.memoryAI(
      owner ?? 'group_group_test',
      groupId: 'group_test',
      characterId: member,
    )!;
  }

  test('私聊提炼带上人设、关系和既有记忆，忽略错误、内部附件路径与重复条目', () async {
    await db.upsertMemory(item('old', '我拍过山。', 1));
    await db.upsertMemory(item('other', '私有数据', 1, owner: 'd'));
    final history = [
      ChatMessage(
        id: 'first',
        role: 'user',
        content: '［图片：/private/folder/pic.jpg］',
        createdAt: 123,
      ),
      ChatMessage(
        id: 'error',
        role: 'error',
        content: '需要排除的错误',
        createdAt: 124,
      ),
      ChatMessage(
        id: 'last',
        role: 'assistant',
        content: '周六约好去海边',
        createdAt: 125,
      ),
    ];
    expect(
      await state.extractMemory(
        ai,
        history,
        complete: (messages) async {
          final json = payload(messages);
          expect(messages.first['content'], contains('第一人称'));
          expect(messages.first['content'], contains('每条只写一件事'));
          expect(json['设定'], containsPair('身份与人设', '摄影师'));
          expect(json['设定'], containsPair('关系', '同事'));
          expect(json['设定'], containsPair('对话对象', '阿宁'));
          final turns = json['对话记录'] as List;
          expect(turns, hasLength(2));
          expect(turns.first, contains('pic.jpg'));
          expect(turns.first, isNot(contains('/private')));
          expect(turns.last, contains('周六'));
          expect((json['既有记忆'] as List).single, contains('我拍过山'));
          return jsonEncode(['我拍过山', '我和阿宁约好周六去海边。']);
        },
      ),
      isTrue,
    );
    expect((await db.getMemories('c')).last.content, '我和阿宁约好周六去海边。');
  });

  test('群整体中立，群独立和同步使用群身份及接口并区分同名成员', () {
    final whole = configureGroup('whole');
    final request = whole.lens.request('test', {});
    expect(request.first['content'], contains('中立第三人称'));
    expect(jsonEncode(payload(request)), isNot(contains('摄影师')));
    expect(whole.lens.memberName('c'), isNot(whole.lens.memberName('d')));
    final separate = configureGroup(
      'separate',
      owner: 'group_group_test_char_c',
      member: 'c',
    );
    expect(separate.model, '群聊模型');
    expect(separate.lens.instruction, contains('第一人称'));
    expect(separate.lens.player, '群内名字');
    expect(separate.lens.identity.userRelation, '群内关系');
    expect(
      state.memoryAI('c', groupId: 'group_test', characterId: 'c'),
      isNull,
    );
    final synced = configureGroup('synced', owner: 'c', member: 'c');
    expect(synced.lens.owner, 'c');
    expect(synced.lens.character!.persona, '摄影师');
    state.providers.removeWhere((p) => p.id == 'g');
    expect(
      state.memoryAI('c', groupId: 'group_test', characterId: 'c'),
      isNull,
    );
  });

  test('两百余条分批改写再合并、跨批候选合并、待核实标记和超长原文保护', () async {
    final source = [
      item('pin', '置顶规则', 1, pinned: true),
      item('long', List.filled(7300, '字').join(), 2),
      for (int i = 0; i < 208; i++)
        item('mem$i', i == 0 || i == 207 ? '相约拍星星' : '事件${i}号', i + 3),
    ];
    var rewriteCalls = 0;
    var mergeCalls = 0;
    var progress = 0;
    final review = await MemoryReview.prepare(
      ai.lens,
      't',
      source,
      fakeModel(
        rewrite: (json, call, messages) {
          rewriteCalls++;
          final rows = json['待改写'] as List;
          expect(rows.length, lessThanOrEqualTo(8));
          for (final row in rows) {
            expect(row['原文'], isNot('置顶规则'));
            expect((row['原文'] as String).length, lessThan(7300));
          }
          return rewriteAll(json, (s) => '我记得$s');
        },
        merge: (json, call, messages) {
          mergeCalls++;
          final batch = json['本批'] as List;
          final candidates = json['可合并候选'] as List;
          final older = candidates
              .where((r) => (r['内容'] as String).contains('相约拍星星'))
              .firstOrNull;
          final target = batch
              .where((r) => r['内容'] == '我记得相约拍星星')
              .firstOrNull;
          if (older == null || target == null) return '[]';
          return jsonEncode([
            proposal(
              [target['id']],
              '我记得曾约拍星星，一说周六，一说周日',
              ref: older['id'] as String,
              conflict: true,
            ),
          ]);
        },
      ),
      cancelled: () => false,
      onProgress: (d, t) {
        expect(t, 209);
        progress = d;
      },
    );
    expect(rewriteCalls, 26);
    expect(mergeCalls, 26);
    expect(progress, 209);
    expect(review.after, hasLength(source.length - 1));
    expect(review.mergeFallback, isFalse);
    expect(review.after.where((m) => m.pinned).single.content, '置顶规则');
    expect(
      review.changes.where((c) => c.skipped).single.result.content.length,
      7300,
    );
    final merged = review.changes.singleWhere((c) => c.sources.length == 2);
    expect(merged.result.content, startsWith(conflictTag));
    expect(merged.result.createdAt, 210);
  });

  test('备份先于网络；预览前原文不动；事务写回后可只撤销受影响的条目', () async {
    final first = item('a', '周六拍照', 2);
    final second = item('b', '约好周六拍照', 3);
    final pinned = item('pin', '不要暴露身份', 4, pinned: true);
    for (final m in [
      first,
      second,
      pinned,
      item('foreign', '另一份记忆', 2, owner: 'd'),
    ]) {
      await db.upsertMemory(m);
    }
    final review = await state.prepareMemoryReview(
      ai,
      complete: fakeModel(
        rewrite: (json, call, messages) async {
          expect(await (await db.db).query('memory_backups'), hasLength(1));
          expect(await db.getMemories('c'), hasLength(3));
          expect(
            (json['待改写'] as List).map((r) => r['原文']),
            ['周六拍照', '约好周六拍照'],
          );
          return rewriteAll(json, (s) => '我记得$s');
        },
        merge: (json, call, messages) =>
            jsonEncode([proposal(['n1', 'n2'], '我约好周六拍照')]),
      ),
      cancelled: () => false,
      onProgress: (_, _) {},
    );
    expect(review, isNotNull);
    expect((await db.getMemories('c')).map((m) => m.content), [
      first.content,
      second.content,
      pinned.content,
    ]);
    expect(await state.applyMemoryReview(review!), isTrue);
    await state.discardMemoryReview(review);
    expect((await db.getMemories('c')).map((m) => m.content), [
      '我约好周六拍照',
      pinned.content,
    ]);
    await db.upsertMemory(item('new', '后来新建', 5));
    await db.upsertMemory(pinned.copyWith(content: '改过的规则'));
    expect(await state.rollbackMemoryReview('c'), isTrue);
    expect((await db.getMemories('c')).map((m) => m.content), [
      first.content,
      second.content,
      '改过的规则',
      '后来新建',
    ]);
    expect((await db.getMemories('d')).single.content, '另一份记忆');
  });

  test('改写不合格会重试并保持原文；取消不改动；合并失败保留逐条改写', () async {
    await db.upsertMemory(item('a', '第一条', 1));
    await db.upsertMemory(item('b', '第二条', 2));
    for (final ids in [
      ['n1'],
      ['n1', 'n1'],
      ['n1', 'n3'],
    ]) {
      var calls = 0;
      await expectLater(
        state.prepareMemoryReview(
          ai,
          complete: fakeModel(
            rewrite: (json, call, messages) {
              calls++;
              return jsonEncode([
                for (final id in ids) {'id': id, 'text': '改写$id'},
              ]);
            },
          ),
          cancelled: () => false,
          onProgress: (_, _) {},
        ),
        throwsFormatException,
      );
      expect(calls, 2);
      expect((await db.getMemories('c')).map((m) => m.content), ['第一条', '第二条']);
      expect(await (await db.db).query('memory_backups'), isEmpty);
    }

    final pending = Completer<String>();
    final called = Completer<void>();
    var cancelled = false;
    final future = state.prepareMemoryReview(
      ai,
      complete: (_) {
        called.complete();
        return pending.future;
      },
      cancelled: () => cancelled,
      onProgress: (_, _) {},
    );
    await called.future;
    cancelled = true;
    pending.complete('[]');
    await expectLater(future, throwsA(isA<MemoryReviewCancelled>()));
    expect((await db.getMemories('c')).map((m) => m.content), ['第一条', '第二条']);
    expect(await (await db.db).query('memory_backups'), isEmpty);

    var mergeCalls = 0;
    final review = (await state.prepareMemoryReview(
      ai,
      complete: fakeModel(
        rewrite: (json, call, messages) =>
            rewriteAll(json, (s) => '我记得$s'),
        merge: (json, call, messages) {
          mergeCalls++;
          return jsonEncode([proposal(['n1', 'n9'], '我把两件事合成一件')]);
        },
      ),
      cancelled: () => false,
      onProgress: (_, _) {},
    ))!;
    expect(mergeCalls, 2);
    expect(review.mergeFallback, isTrue);
    expect(review.after.map((m) => m.content), ['我记得第一条', '我记得第二条']);
    expect((await db.getMemories('c')).map((m) => m.content), ['第一条', '第二条']);
    await state.discardMemoryReview(review);
    expect(await (await db.db).query('memory_backups'), isEmpty);
  });

  test('整理保留多条：逐条改写视角，只合并相似重复', () async {
    await db.upsertMemory(item('a', '用户自称周六拍照', 2));
    await db.upsertMemory(item('b', '用户又约好周六拍照', 3));
    await db.upsertMemory(item('c', '用户喜欢猫', 4));
    await db.upsertMemory(item('d', '用户明天去书店', 5));
    final review = (await state.prepareMemoryReview(
      ai,
      complete: fakeModel(
        rewrite: (json, call, messages) {
          final task = messages.first['content'] as String;
          expect(task, contains('第一人称'));
          expect(task, contains('不要合并不同条目'));
          expect((json['待改写'] as List).map((r) => r['原文']), [
            '用户自称周六拍照',
            '用户又约好周六拍照',
            '用户喜欢猫',
            '用户明天去书店',
          ]);
          return jsonEncode([
            {'id': 'n1', 'text': '我周六拍照'},
            {'id': 'n2', 'text': '我约好周六拍照'},
            {'id': 'n3', 'text': '我喜欢猫'},
            {'id': 'n4', 'text': '我明天去书店'},
          ]);
        },
        merge: (json, call, messages) {
          final task = messages.first['content'] as String;
          expect(task, contains('默认每条保持独立'));
          expect((json['本批'] as List).map((r) => r['内容']), [
            '我周六拍照',
            '我约好周六拍照',
            '我喜欢猫',
            '我明天去书店',
          ]);
          return jsonEncode([proposal(['n1', 'n2'], '我和阿宁约好周六拍照')]);
        },
      ),
      cancelled: () => false,
      onProgress: (_, _) {},
    ))!;
    expect(review.mergeFallback, isFalse);
    expect(review.after, hasLength(3));
    expect(review.changes, hasLength(3));
    final merged = review.changes.singleWhere((c) => c.sources.length == 2);
    expect(merged.sources.map((m) => m.id), ['a', 'b']);
    expect(review.after.where((m) => m.content.contains('用户')), isEmpty);
  });

  test('已经是第一人称的记忆不改写，模型硬改也会被忽略', () async {
    await db.upsertMemory(item('a', '我拍过山。', 1));
    await db.upsertMemory(item('b', '用户喜欢猫。', 2));
    await db.upsertMemory(item('c', '阿宁说她喜欢海。', 3));
    var rewriteCalls = 0;
    var mergeCalls = 0;
    final review = (await state.prepareMemoryReview(
      ai,
      complete: fakeModel(
        rewrite: (json, call, messages) {
          rewriteCalls++;
          final rows = json['待改写'] as List;
          expect(rows.map((r) => r['原文']), ['用户喜欢猫。', '阿宁说她喜欢海。']);
          expect(rows.map((r) => r['id']), ['n2', 'n3']);
          return jsonEncode([
            {'id': 'n2', 'text': '我喜欢猫。'},
            {'id': 'n3', 'text': '我记得阿宁说她喜欢海。'},
          ]);
        },
        merge: (json, call, messages) {
          mergeCalls++;
          expect((json['本批'] as List).map((r) => r['内容']), [
            '我拍过山。',
            '我喜欢猫。',
            '我记得阿宁说她喜欢海。',
          ]);
          return jsonEncode([proposal(['n1'], '我硬改写的山')]);
        },
      ),
      cancelled: () => false,
      onProgress: (_, _) {},
    ))!;
    expect(rewriteCalls, 1);
    expect(mergeCalls, 1);
    expect(review.mergeFallback, isFalse);
    expect(review.after.map((m) => m.content), [
      '我拍过山。',
      '我喜欢猫。',
      '我记得阿宁说她喜欢海。',
    ]);
    expect(review.changes, hasLength(2));
    await state.discardMemoryReview(review);
  });

  test('群整体整理不改人称，只合并相似重复', () async {
    final whole = configureGroup('whole');
    await db.upsertMemory(item('a', '用户喜欢猫', 1, owner: 'group_group_test'));
    await db.upsertMemory(
      item('b', '阿宁和小林去了海边', 2, owner: 'group_group_test'),
    );
    await db.upsertMemory(
      item('c', '阿宁和小林去海边拍照', 3, owner: 'group_group_test'),
    );
    final review = (await state.prepareMemoryReview(
      whole,
      complete: fakeModel(
        rewrite: (json, call, messages) => throw StateError('群整体不应改写人称'),
        merge: (json, call, messages) {
          final task = messages.first['content'] as String;
          expect(task, contains('中立第三人称'));
          expect(task, isNot(contains('第一人称')));
          expect((json['本批'] as List).map((r) => r['内容']), [
            '用户喜欢猫',
            '阿宁和小林去了海边',
            '阿宁和小林去海边拍照',
          ]);
          return jsonEncode([proposal(['n2', 'n3'], '阿宁和小林去海边拍照')]);
        },
      ),
      cancelled: () => false,
      onProgress: (_, _) {},
    ))!;
    expect(review.mergeFallback, isFalse);
    expect(review.after.map((m) => m.content), ['用户喜欢猫', '阿宁和小林去海边拍照']);
    await state.discardMemoryReview(review);
  });

  test('过期预览拒绝写回，后续编辑的整理结果拒绝回滚', () async {
    final original = item('a', '最初记录', 1);
    await db.upsertMemory(original);
    final rewrite = fakeModel(
      rewrite: (json, call, messages) => rewriteAll(json, (s) => '我记得$s'),
    );
    final review = (await state.prepareMemoryReview(
      ai,
      complete: rewrite,
      cancelled: () => false,
      onProgress: (_, _) {},
    ))!;
    await db.upsertMemory(original.copyWith(content: '用户修改'));
    expect(await state.applyMemoryReview(review), isFalse);
    await state.discardMemoryReview(review);
    final next = (await state.prepareMemoryReview(
      ai,
      complete: rewrite,
      cancelled: () => false,
      onProgress: (_, _) {},
    ))!;
    expect(await state.applyMemoryReview(next), isTrue);
    await state.discardMemoryReview(next);
    await db.upsertMemory(original.copyWith(content: '之后手动修正'));
    expect(await state.rollbackMemoryReview('c'), isFalse);
    expect((await db.getMemories('c')).single.content, '之后手动修正');
  });

  test('自动写记忆默认第一人称，群整体保持中立第三人称', () async {
    final history = [
      ChatMessage(id: 'm', role: 'user', content: '周六去拍照', createdAt: 1),
    ];
    expect(
      await state.extractMemory(
        ai,
        history,
        complete: (messages) async {
          final task = messages.first['content'] as String;
          expect(task, contains('第一人称'));
          expect(task, contains('每条只写一件事'));
          return jsonEncode(['我周六要和阿宁去拍照']);
        },
      ),
      isTrue,
    );
    expect((await db.getMemories('c')).single.content, '我周六要和阿宁去拍照');

    final whole = configureGroup('whole');
    expect(
      await state.extractMemory(
        whole,
        history,
        complete: (messages) async {
          final task = messages.first['content'] as String;
          expect(task, contains('中立第三人称'));
          expect(task, isNot(contains('第一人称')));
          return jsonEncode(['周六大家约好去拍照']);
        },
      ),
      isTrue,
    );
    expect((await db.getMemories('group_group_test')).single.content, '周六大家约好去拍照');
  });

  test('升级旧数据库后保留原记忆，写回和撤销跨重启有效', () async {
    final dir = await Directory.systemTemp.createTemp('mostaron-memory-test');
    addTearDown(() => dir.delete(recursive: true));
    final path = '${dir.path}/db.sqlite';
    final legacy = await databaseFactoryFfi.openDatabase(
      path,
      options: OpenDatabaseOptions(
        version: 10,
        onCreate: (d, _) async {
          await d.execute(
            'CREATE TABLE memories (id TEXT PRIMARY KEY, character_id TEXT, content TEXT, pinned INTEGER, created_at INTEGER, kind TEXT, summary_of TEXT)',
          );
        },
      ),
    );
    final old = item('a', '旧版本的记忆', 1);
    await legacy.insert('memories', old.toMap());
    await legacy.close();
    final upgraded = AppDatabase.withDatabaseFactory(databaseFactoryFfi, path);
    final before = await upgraded.prepareMemoryBackup('c', 'token');
    expect(before.single.content, old.content);
    expect(
      await upgraded.applyMemoryReview('c', 'token', [
        old.copyWith(content: '整理后'),
      ]),
      isTrue,
    );
    await (await upgraded.db).close();
    final reopened = AppDatabase.withDatabaseFactory(databaseFactoryFfi, path);
    expect(await reopened.rollbackMemoryReview('c'), isTrue);
    expect((await reopened.getMemories('c')).single.content, old.content);
    await (await reopened.db).close();
  });
}
