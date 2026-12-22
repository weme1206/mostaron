import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mostaron/src/data/db.dart';
import 'package:mostaron/src/models/models.dart';
import 'package:mostaron/src/services/memory_helper.dart';
import 'package:mostaron/src/services/memory_review.dart';
import 'package:mostaron/src/services/prompt_builder.dart';
import 'package:mostaron/src/state/app_state.dart';
import 'package:mostaron/src/ui/chat_screen.dart';
import 'package:mostaron/src/ui/memory_screen.dart';
import 'package:provider/provider.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _State extends AppState {
  _State(AppDatabase db) : super(database: db) {
    settings.memoryAutoPrune = false;
    characters = [Character(id: 'c', name: '林', providerId: 'p')];
    providers = [
      ProviderConfig(
        id: 'p',
        name: '测试',
        baseUrl: 'http://localhost',
        apiKey: '',
        model: 'mock',
      ),
    ];
    groups = [
      ChatGroup(id: 'g', name: '群', providerId: 'p', memberIds: ['c']),
    ];
  }

  String response = '["旧记忆 0","新事实甲","新事实乙"]';
  MemoryCall? model;
  Completer<void>? pause;
  int reads = 0, writes = 0;

  @override
  Future<bool> extractMemory(
    MemoryAI ai,
    List<ChatMessage> history, {
    MemoryCall? complete,
  }) => super.extractMemory(
    ai,
    history,
    complete: complete ?? model ?? (_) async => response,
  );

  @override
  Future<List<MemoryItem>> memoriesFor(String? characterId) {
    reads++;
    return super.memoriesFor(characterId);
  }

  @override
  Future<List<MemoryItem>?> saveMemoryEdits(
    List<MemoryItem> before,
    List<MemoryItem> after,
    String action,
  ) async {
    writes++;
    if (pause != null) await pause!.future;
    return super.saveMemoryEdits(before, after, action);
  }
}

MemoryItem _row(int i, {bool pinned = false, int? event}) => MemoryItem(
  id: 'm$i',
  characterId: 'c',
  content: '旧记忆 $i',
  createdAt: 1700000000000 + i,
  eventAt: event,
  pinned: pinned,
  origin: 'manual',
);

final _turn = ChatMessage(
  id: 't',
  role: 'user',
  content: '我们明天去郊游',
  createdAt: 1,
);

Future<void> _frames(WidgetTester tester, [int count = 12]) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(milliseconds: 65));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 6)),
    );
  }
}

void main() {
  late AppDatabase db;
  late _State state;
  setUp(() async {
    sqfliteFfiInit();
    db = AppDatabase.withDatabaseFactory(
      databaseFactoryFfiNoIsolate,
      inMemoryDatabasePath,
    );
    await db.db;
    state = _State(db);
  });
  tearDown(() async {
    state.dispose();
    await (await db.db).close();
  });

  Future<void> seed(int count, {int future = 0}) async {
    final batch = (await db.db).batch();
    for (var i = 0; i < count + future; i++) {
      batch.insert(
        'memories',
        _row(
          i,
          event: i >= count ? DateTime(2099).millisecondsSinceEpoch + i : null,
        ).toMap(),
      );
    }
    await batch.commit(noResult: true);
    final session = await state.getOrCreateSession('c');
    await db.insertMessage(
      ChatMessage(
        id: 'user',
        role: 'user',
        sessionId: session.id,
        content: '周末出发',
        createdAt: 1,
      ),
    );
  }

  Future<void> open(WidgetTester tester, {bool reduced = false}) async {
    tester.view.physicalSize = const Size(360, 740);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: state,
        child: MaterialApp(
          home: MediaQuery(
            data: MediaQueryData(
              size: const Size(360, 740),
              disableAnimations: reduced,
            ),
            child: const MemoryScreen(characterId: 'c'),
          ),
        ),
      ),
    );
    await _frames(tester);
  }

  Future<void> menu(WidgetTester tester, String label) async {
    await tester.tap(find.byTooltip('记忆操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(label));
    await _frames(tester, 18);
  }

  test('私聊与群聊的新增批次相互独立，不收藏、不改动旧收藏、重复生成不触发定位', () async {
    await db.upsertMemory(_row(0, pinned: true));
    final ai = state.memoryAI('c')!;
    final group = state.memoryAI('group_g', groupId: 'g')!;
    expect(await state.extractMemory(ai, [_turn]), isTrue);
    expect(await state.extractMemory(group, [_turn]), isTrue);
    final priv = await db.getMemories('c');
    final shared = await db.getMemories('group_g');
    expect(shared.every((m) => !m.pinned), isTrue);
    expect(priv.where((m) => m.pinned).single.id, 'm0');
    expect(PromptBuilder.agentsMd(priv).trim(), '- 旧记忆 0');
    expect(state.takeGenerated('c'), priv.skip(1).map((m) => m.id).toSet());
    expect(state.takeGenerated('group_g'), shared.map((m) => m.id).toSet());
    expect(await state.extractMemory(ai, [_turn]), isFalse);
    expect(state.takeGenerated('c'), isEmpty);
  });

  test('达到上限并选择 100% 清理时，新生成的整批记忆及原有收藏均保留', () async {
    await seed(8);
    await db.upsertMemory(_row(9, pinned: true));
    state.settings
      ..memoryAutoPrune = true
      ..memoryLimit = 10
      ..memoryCompressCountRatio = 1
      ..memoryCompressKeepRatio = 1;
    final compressed = state.memoryUpdates.where((o) => o == 'c').skip(1).first;
    expect(await state.extractMemory(state.memoryAI('c')!, [_turn]), isTrue);
    await compressed.timeout(const Duration(seconds: 3));
    final rows = await db.getMemories('c');
    expect(rows.map((m) => m.content), ['旧记忆 9', '新事实甲', '新事实乙']);
    expect(rows.where((m) => m.pinned).single.id, 'm9');
  });

  test('数据库拒绝过期结果，AI 写入即使传入旧的置顶标志也保持未收藏', () async {
    final revision = db.memoryDataRevision;
    await db.deleteMemoriesFor('c');
    expect(await db.insertExtractedMemory(_row(0), revision), isEmpty);
    final ids = await db.insertExtractedMemory(
      _row(1, pinned: true),
      db.memoryDataRevision,
    );
    expect(ids, ['m1']);
    expect((await db.getMemories('c')).single.pinned, isFalse);
  });

  test('智能整理检查新生成的第一人称记忆，空结果时说明已检查并且缓存结果', () async {
    final generated = await db.insertExtractedMemory(
      _row(1, pinned: true).copyWith(content: '我记得上次去海边'),
      db.memoryDataRevision,
    );
    expect(generated, ['m1']);
    var calls = 0;
    final review = await state.prepareMemoryReview(
      state.memoryAI('c')!,
      mode: ReviewMode.smart,
      complete: (_) async {
        calls++;
        return '[]';
      },
      cancelled: () => false,
      onProgress: (_, _) {},
    );
    expect(review, isNotNull);
    expect(review!.stats!.processed, 1);
    expect(review.stats!.requests, 1);
    expect(review.changes, isEmpty);
    expect(review.stamps, contains('m1'));
    expect(await state.applyMemoryReview(review), isTrue);
    await state.discardMemoryReview(review);
    final repeated = await state.prepareMemoryReview(
      state.memoryAI('c')!,
      mode: ReviewMode.smart,
      complete: (_) async {
        calls++;
        return '[]';
      },
      cancelled: () => false,
      onProgress: (_, _) {},
    );
    expect(repeated!.stats!.requests, 0);
    expect(repeated.stats!.processed, 0);
    expect(calls, 1);
    await state.discardMemoryReview(repeated);
  });

  testWidgets('长列表连续收藏不闪屏、不移动，重复点击合并，最近提示会消失', (tester) async {
    await tester.runAsync(() => seed(60));
    await open(tester);
    await tester.drag(
      find.byType(ScrollablePositionedList),
      const Offset(0, -690),
    );
    await tester.pumpAndSettle();
    final buttons = find.byTooltip('收藏').hitTestable();
    final a = tester.getCenter(buttons.at(1));
    final b = tester.getCenter(buttons.at(2));
    final reads = state.reads;
    state.pause = Completer<void>();
    await tester.tapAt(a);
    await tester.pump();
    await tester.tapAt(a);
    await tester.tapAt(b);
    await tester.pump(const Duration(milliseconds: 150));
    expect(state.writes, 2);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(find.byTooltip('新增记忆'), findsOneWidget);
    expect(tester.getCenter(buttons.at(1)), a);
    state.pause!.complete();
    await _frames(tester);
    final saved = find.byTooltip('取消收藏').hitTestable();
    expect(saved, findsNWidgets(2));
    expect(tester.getCenter(saved.at(0)), a);
    expect(tester.getCenter(saved.at(1)), b);
    expect(state.reads, reads);
    expect(find.textContaining('刚刚收藏'), findsOneWidget);
    await tester.pump(const Duration(seconds: 31));
    expect(find.textContaining('刚刚收藏'), findsNothing);
    await tester.tapAt(a);
    await _frames(tester);
    expect(saved, findsOneWidget);
    expect(tester.getCenter(saved), b);
    expect(tester.takeException(), isNull);
  });

  testWidgets('时间线批量收藏不跳转，退出再进入只提醒该批次', (tester) async {
    await tester.runAsync(() => seed(18));
    await open(tester);
    await menu(tester, '剧情时间线');
    final initial = tester.getTopLeft(find.text('旧记忆 2'));
    await tester.longPress(find.text('旧记忆 1'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('旧记忆 2'));
    await tester.pump();
    await tester.tap(find.text('收藏'));
    await _frames(tester);
    expect(find.textContaining('刚刚收藏'), findsNWidgets(2));
    expect(tester.getTopLeft(find.text('旧记忆 2')), initial);
    await tester.pumpWidget(const SizedBox());
    await open(tester);
    expect(find.textContaining('刚刚收藏'), findsNWidgets(2));
    expect(
      tester.getTopLeft(find.text('旧记忆 0')).dy,
      lessThan(tester.getTopLeft(find.text('旧记忆 1')).dy),
    );
    await tester.tap(find.byTooltip('收藏').first);
    await _frames(tester);
    expect(find.textContaining('刚刚收藏'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('菜单生成定位到去重后的新条目，后面还有未来剧情，重复生成保持浏览位置', (tester) async {
    await tester.runAsync(() => seed(80, future: 18));
    await open(tester);
    await menu(tester, 'AI 生成记忆');
    expect(find.text('新事实甲').hitTestable(), findsOneWidget);
    expect(find.text('新事实乙').hitTestable(), findsOneWidget);
    expect(find.byTooltip('取消收藏'), findsNothing);
    expect(find.textContaining('刚刚生成'), findsNWidgets(2));
    await tester.drag(
      find.byType(ScrollablePositionedList),
      const Offset(0, 330),
    );
    await tester.pumpAndSettle();
    final item = find.byTooltip('收藏').hitTestable().at(1);
    final position = tester.getCenter(item);
    await menu(tester, 'AI 生成记忆');
    expect(find.textContaining('没有可保存的新记忆'), findsOneWidget);
    expect(tester.getCenter(item), position);
    expect(tester.takeException(), isNull);
  });

  testWidgets('搜索遮住生成结果时可恢复搜索，开启减少动画仍可定位', (tester) async {
    await tester.runAsync(() => seed(30));
    await open(tester, reduced: true);
    await tester.tap(find.byTooltip('搜索'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '不匹配');
    await tester.pump();
    expect(find.text('没有符合条件的记忆'), findsOneWidget);
    await menu(tester, 'AI 生成记忆');
    expect(find.text('新事实甲').hitTestable(), findsOneWidget);
    await tester.tap(find.text('恢复'));
    await tester.pumpAndSettle();
    expect(find.text('不匹配'), findsOneWidget);
    expect(find.text('没有符合条件的记忆'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('收藏筛选内取消最后一条后可清除筛选，原记忆仍存在', (tester) async {
    await tester.runAsync(() async {
      await seed(5);
      await db.upsertMemory(_row(2, pinned: true));
    });
    await open(tester);
    await tester.tap(find.byTooltip('筛选'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('收藏'));
    await tester.tap(find.text('应用'));
    await tester.pumpAndSettle();
    expect(find.text('匹配 1 / 5 条'), findsOneWidget);
    await tester.tap(find.byTooltip('取消收藏'));
    await _frames(tester);
    expect(find.text('没有符合条件的记忆'), findsOneWidget);
    await tester.tap(find.text('清除筛选'));
    await tester.pumpAndSettle();
    expect(find.text('旧记忆 2'), findsOneWidget);
    expect(find.byTooltip('取消收藏'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('生成后立即压缩时，新条目不会被移走或错误定位', (tester) async {
    await tester.runAsync(() => seed(55));
    state.settings
      ..memoryAutoPrune = true
      ..memoryLimit = 50
      ..memoryCompressCountRatio = 1
      ..memoryCompressKeepRatio = 1;
    await open(tester);
    await menu(tester, 'AI 生成记忆');
    expect(find.text('新事实甲').hitTestable(), findsOneWidget);
    expect(find.text('新事实乙').hitTestable(), findsOneWidget);
    expect(find.textContaining('共 2 条'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('聊天后台生成只在第一次进入时定位，退出再进不会重复跳动', (tester) async {
    await tester.runAsync(() async {
      await seed(45);
      await state.extractMemory(state.memoryAI('c')!, [_turn]);
    });
    await open(tester);
    expect(find.text('新事实甲').hitTestable(), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await open(tester);
    expect(find.text('旧记忆 0').hitTestable(), findsOneWidget);
    expect(find.textContaining('刚刚生成'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('单聊自动记忆请求未结束也能发下一条，并在每轮使用最新记忆', (tester) async {
    await tester.runAsync(() async {
      await seed(1);
      await db.upsertCharacter(state.characters.single);
      final session = await state.getOrCreateSession('c');
      await db.insertMessage(
        ChatMessage(
          id: 'previous',
          role: 'assistant',
          sessionId: session.id,
          content: '收到',
          createdAt: 2,
        ),
      );
    });
    state.settings.autoMemoryEvery = 2;
    final pending = Completer<String>();
    var extracting = false;
    state.model = (_) {
      extracting = true;
      return pending.future;
    };
    final prompts = <String>[];
    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: state,
        child: const MaterialApp(home: ChatScreen(characterId: 'c')),
      ),
    );
    await _frames(tester);
    Future<void> send(String message) async {
      await tester.enterText(find.byType(TextField), message);
      final button = tester.widget<IconButton>(
        find.widgetWithIcon(IconButton, Icons.send),
      );
      http.runWithClient(
        button.onPressed!,
        () => MockClient((request) async {
          prompts.add(
            jsonDecode(request.body)['messages'][0]['content'] as String,
          );
          return http.Response(
            'data: {"choices":[{"delta":{"content":"OK"}}]}\n\ndata: [DONE]\n\n',
            200,
          );
        }),
      );
      await _frames(tester, 18);
    }

    await send('第一轮');
    expect(prompts.single, contains('旧记忆 0'));
    expect(extracting, isTrue);
    await tester.runAsync(() async {
      await db.deleteMemory('m0');
      await db.upsertMemory(_row(2, pinned: true));
    });
    await send('继续说');
    expect(prompts, hasLength(2));
    expect(prompts.last, isNot(contains('旧记忆 0')));
    expect(prompts.last, contains('旧记忆 2'));
    pending.complete('["过期的提炼结果"]');
    await _frames(tester);
    final rows = await tester.runAsync(() => db.getMemories('c'));
    expect(rows!.single.id, 'm2');
    expect(tester.takeException(), isNull);
  });
}
