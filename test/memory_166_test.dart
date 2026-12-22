import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mostaron/src/data/db.dart';
import 'package:mostaron/src/models/models.dart';
import 'package:mostaron/src/services/memory_helper.dart';
import 'package:mostaron/src/services/memory_review.dart';
import 'package:mostaron/src/services/prompt_builder.dart';
import 'package:mostaron/src/state/app_state.dart';
import 'package:mostaron/src/ui/memory_screen.dart';
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

MemoryItem row(String id, String text, {int? event, bool locked = false}) =>
    MemoryItem(
      id: id,
      characterId: 'c',
      content: text,
      createdAt: 1700000000000,
      eventAt: event,
      locked: locked,
      origin: 'manual',
    );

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
    state.characters = [Character(id: 'c', name: '林', providerId: 'p')];
    state.providers = [
      ProviderConfig(
        id: 'p',
        name: '测试',
        baseUrl: 'http://localhost',
        apiKey: '',
        model: 'mock',
      ),
    ];
    ai = state.memoryAI('c')!;
  });
  tearDown(() async {
    state.dispose();
    await (await db.db).close();
  });

  Future<MemoryReview> smart(MemoryCall call, {Set<String>? selected}) async =>
      (await state.prepareMemoryReview(
        ai,
        mode: ReviewMode.smart,
        selected: selected,
        complete: call,
        cancelled: () => false,
        onProgress: (_, _) {},
      ))!;
  Future<void> apply(MemoryReview review) async {
    expect(await state.applyMemoryReview(review), isTrue);
    await state.discardMemoryReview(review);
  }

  test('迁移 v11，纠正旧时间，编辑与恢复可跨重启，保存上限 20 版，删除时清除', () async {
    final temp = await Directory.systemTemp.createTemp('mostaron166');
    addTearDown(() => temp.delete(recursive: true));
    final path = '${temp.path}/test.db';
    const id = '1700000000000000';
    final old = await databaseFactoryFfi.openDatabase(
      path,
      options: OpenDatabaseOptions(
        version: 11,
        onCreate: (d, _) async {
          await d.execute(
            'CREATE TABLE memories (id TEXT PRIMARY KEY,character_id TEXT, content TEXT, pinned INTEGER,created_at INTEGER,kind TEXT,summary_of TEXT)',
          );
          await d.execute(
            'CREATE TABLE memory_backups(owner TEXT,slot TEXT,saved_at INTEGER,snapshot TEXT)',
          );
          await d.insert(
            'memories',
            MemoryItem(id: id, characterId: 'c', content: '旧记忆').toMap(),
          );
        },
      ),
    );
    await old.close();
    var store = AppDatabase.withDatabaseFactory(databaseFactoryFfi, path);
    var m = (await store.getMemories('c')).single;
    expect(m.createdAt, 1700000000000);
    for (var n = 1; n <= 23; n++) {
      expect(
        await store.editMemories(
          [m],
          [m.copyWith(eventAt: n, content: 'v$n', locked: n == 23)],
          '修改',
        ),
        isTrue,
      );
      m = (await store.getMemories('c')).single;
    }
    await (await store.db).close();
    store = AppDatabase.withDatabaseFactory(databaseFactoryFfi, path);
    final versions = await store.history(id);
    expect(versions.length, 20);
    expect(versions.first.item.content, 'v22');
    expect(await store.editMemories([m], [versions.first.item], '恢复'), isTrue);
    expect((await store.history(id)).first.item.locked, isTrue);
    expect((await store.getMemories('c')).single.time, 22);
    expect((await store.getMemories('c')).single.createdAt, 1700000000000);
    await store.deleteMemory(id);
    expect(await store.history(id), isEmpty);
    await (await store.db).close();
  });

  test('锁定与剧情时间分离，提示词含剧情时间，聊天清理仍按创建时间', () async {
    final a = row(
      'a',
      '遇见',
      event: DateTime(1950, 1, 1).millisecondsSinceEpoch,
    );
    final b = row('b', '锁定', locked: true);
    await db.upsertMemory(a);
    await db.upsertMemory(b);
    expect(PromptBuilder.recentMemories([a, b]), contains('剧情时间 1950'));
    expect(PromptBuilder.agentsMd([b]), isEmpty);
    expect(await db.compressMemoryRows('c', [b], []), isFalse);
    await db.deleteMemoriesFor('c', fromMs: a.createdAt);
    expect((await db.getMemories('c')).single.id, 'b');
  });

  test('极速无需模型，完全重复合并，不同时间和锁定保护，手动合并可撤销', () async {
    final a = row('a', '我喜欢猫。');
    final b = row('b', '我喜欢猫');
    for (final m in [
      a,
      b,
      row('c', '我喜欢猫', event: 300),
      row('d', '我喜欢猫', locked: true),
    ]) {
      await db.upsertMemory(m);
    }
    final review = (await state.localReview(
      'c',
      null,
      () => false,
      (_, _) {},
    ))!;
    expect(review.after.length, 3);
    expect(review.stats!.requests, 0);
    await apply(review);
    expect(await state.rollbackMemoryReview('c'), isTrue);
    expect(
      await state.mergeManually('c', [
        a,
        b,
      ], MemoryChange.rewrite([a, b], '手动合并').result),
      isTrue,
    );
    expect((await db.history('a')).first.action, '手动合并');
    expect(await state.rollbackMemoryReview('c'), isTrue);
    expect((await db.getMemories('c')).length, 4);
  });

  test('智能模式只处理变更及相关内容，二次零调用，失败不缓存，人设变化重新检查', () async {
    await db.upsertMemory(row('a', '用户爱吃苹果'));
    await db.upsertMemory(row('b', '我想看星空'));
    var calls = 0;
    Future<String> model(List<Map<String, dynamic>> messages) async {
      calls++;
      expect(jsonEncode(messages), isNot(contains('星空')));
      return '[{"ids":["n1"],"text":"我喜欢吃苹果","conflict":false}]';
    }

    await apply(await smart(model));
    expect(calls, 1);
    expect((await db.memoryStamps('c')).length, 2);
    final second = await smart(model);
    expect(second.stats!.requests, 0);
    await state.discardMemoryReview(second);
    await db.upsertMemory(row('x', '用户也喜欢吃苹果'));
    final failed = await smart((_) async => 'oops');
    expect(failed.stats!.requests, 2);
    expect(failed.stats!.failed, 1);
    expect(failed.stamps, isEmpty);
    await state.discardMemoryReview(failed);
    final third = await smart((messages) async {
      final payload = jsonEncode(messages);
      expect(payload, contains('我喜欢吃苹果'));
      expect(payload, isNot(contains('星空')));
      return '[{"ids":["n1","n2"],"text":"我喜欢吃苹果","conflict":false}]';
    });
    expect(third.stats!.requests, 1);
    await apply(third);
    expect((await db.getMemories('c')).length, 2);
    state.characters = [Character(id: 'c', name: '新名字', providerId: 'p')];
    ai = state.memoryAI('c')!;
    final next = await smart((_) async => '[]');
    expect(next.stats!.processed, 2);
    await state.discardMemoryReview(next);
  });

  test('并发上限为二，选择范围外的内容不参与，超长保留', () async {
    final ids = <String>{};
    for (var i = 0; i < 75; i++) {
      ids.add('$i');
      await db.upsertMemory(row('$i', '用户在第 $i 天练琴'));
    }
    ids.add('long');
    await db.upsertMemory(row('long', '长' * 7500));
    await db.upsertMemory(row('other', '用户私有记录'));
    var running = 0, peak = 0;
    final review = await smart((messages) async {
      expect(jsonEncode(messages), isNot(contains('私有记录')));
      running++;
      if (running > peak) peak = running;
      await Future<void>.delayed(const Duration(milliseconds: 3));
      running--;
      return '[]';
    }, selected: ids);
    expect(peak, 2);
    expect(review.after.length, 77);
    expect(review.changes.single.skipped, isTrue);
    expect(review.stamps, isEmpty);
    await state.discardMemoryReview(review);
  });

  test('自动提炼拆分独立事实，批量编辑过期时拒绝覆盖', () async {
    expect(
      await db.insertExtractedMemory(
        row('a', '第一件事\n第二件事\n第一件事。'),
        db.memoryDataRevision,
      ),
      ['a', 'a_1'],
    );
    final rows = await db.getMemories('c');
    expect(rows.length, 2);
    expect(rows.every((m) => m.origin == 'ai'), isTrue);
    await db.upsertMemory(rows.first.copyWith(content: '用户编辑过'));
    expect(await state.editMemories(rows, [], '删除'), isFalse);
    expect((await db.getMemories('c')).length, 2);
  });

  test('冲突保留待核实，剧情时间不一致禁止合并', () async {
    Future<String> conflict(_) async =>
        '[{"ids":["n1","n2"],"text":"我的生日是5月1日或6月1日","conflict":true}]';
    await db.upsertMemory(row('a', '我的生日是5月1日'));
    await db.upsertMemory(row('b', '我的生日是6月1日'));
    final review = await smart(conflict);
    expect(review.changes.single.caution, isTrue);
    expect(review.after.single.content, startsWith(conflictTag));
    await state.discardMemoryReview(review);
    await db.upsertMemory(row('a', '我的生日是5月1日', event: 500));
    final r = await smart(conflict);
    expect(r.after.length, 2);
    await state.discardMemoryReview(r);
  });

  test('撤销合并同时还原被合并条目的本机历史，保留无关记录', () async {
    await db.upsertMemory(row('a', '我喜欢海'));
    await db.upsertMemory(row('b', '原有的记录'));
    await db.upsertMemory(row('b', '我喜欢海。'));
    final review = (await state.localReview(
      'c',
      null,
      () => false,
      (_, _) {},
    ))!;
    await apply(review);
    expect(await db.history('b'), isEmpty);
    expect(await state.rollbackMemoryReview('c'), isTrue);
    expect((await db.history('b')).single.item.content, '原有的记录');
    expect((await db.getMemories('c')).length, 2);
  });

  test('压缩可追溯，剧情时间保护，锁定和置顶不参与整理', () async {
    final first = row('a', '事实一');
    final second = row('b', '事实二');
    final timed = row('c', '事实三', event: 100);
    for (final m in [first, second, timed]) {
      await db.upsertMemory(m);
    }
    expect(await db.compressMemoryRows('c', [timed], []), isFalse);
    final summary = row(
      's',
      '摘要',
    ).copyWith(kind: 'summary', summaryOf: ['a', 'b']);
    expect(
      await db.compressMemoryRows('c', [first, second], [summary]),
      isTrue,
    );
    final prior = (await db.history('s')).single;
    expect(prior.action, '自动压缩');
    expect(prior.item.content, '事实一\n事实二');
  });

  test('200 条稀疏记忆模拟请求数与增量复用', () async {
    final batch = (await db.db).batch();
    for (var i = 0; i < 200; i++) {
      batch.insert(
        'memories',
        row(
          'm$i',
          '用户 ${String.fromCharCode(0x4e00 + i)}${String.fromCharCode(0x5200 + i)}',
        ).toMap(),
      );
    }
    await batch.commit(noResult: true);
    Future<String> fake(List<Map<String, dynamic>> messages) async {
      final data = jsonDecode(messages[1]['content']);
      final entries = data['本批'] as List;
      return jsonEncode([
        for (final r in entries)
          if (r['改写'] == true)
            {
              'ids': [r['id']],
              'text': (r['内容'] as String).replaceFirst('用户', '我'),
              'conflict': false,
            },
      ]);
    }

    final first = await smart(fake);
    expect(first.after, hasLength(200));
    expect(first.stats!.requests, lessThan(25));
    expect(first.stats!.failed, 0);
    await apply(first);
    final second = await smart(fake);
    expect(second.stats!.requests, 0);
    await state.discardMemoryReview(second);
    await db.upsertMemory(row('new', '用户独有的事'));
    final next = await smart(fake);
    expect(next.stats!.requests, 1);
    debugPrint(
      'mock requests: ${first.stats!.requests}, repeat ${second.stats!.requests}, one new ${next.stats!.requests}',
    );
    await state.discardMemoryReview(next);
  });

  testWidgets('小屏新增与编辑记忆、筛选、打开离线整理', (tester) async {
    tester.view.physicalSize = const Size(360, 760);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    // FFI isolate messages do not run on the widget test's virtual clock.
    await tester.runAsync(() async {
      await (await db.db).close();
    });
    db = AppDatabase.withDatabaseFactory(
      databaseFactoryFfiNoIsolate,
      inMemoryDatabasePath,
    );
    state.dispose();
    state = AppState(database: db);
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: state,
        child: const MaterialApp(home: MemoryScreen(characterId: 'c')),
      ),
    );
    Future<void> settle() async {
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 100));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
      }
    }

    await settle();
    await tester.tap(find.byTooltip('新增记忆'));
    await settle();
    await tester.enterText(find.byType(TextField), '一次旅行');
    await tester.tap(find.text('当前时间'));
    await tester.pump();
    await tester.tap(find.text('保存'));
    await settle();
    await settle();
    expect(find.text('一次旅行'), findsOneWidget);
    await tester.tap(find.text('一次旅行'));
    await settle();
    await settle();
    expect(find.text('编辑记忆'), findsOneWidget);
    await tester.enterText(find.byType(TextField), '新的旅程');
    await tester.tap(find.text('保存'));
    await settle();
    await settle();
    expect(find.text('新的旅程'), findsOneWidget);
    await tester.tap(find.byTooltip('筛选'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('手动'));
    await tester.tap(find.text('应用'));
    await tester.pumpAndSettle();
    expect(find.text('新的旅程'), findsOneWidget);
    await tester.tap(find.text('清除筛选'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('整理'));
    await tester.pumpAndSettle();
    expect(find.text('极速整理'), findsOneWidget);
    expect(find.textContaining('0 Token'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
