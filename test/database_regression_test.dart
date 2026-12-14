import 'package:flutter_test/flutter_test.dart';
import 'package:mostaron/src/data/db.dart';
import 'package:mostaron/src/models/models.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  late AppDatabase store;
  setUp(() async {
    sqfliteFfiInit();
    store = AppDatabase.withDatabaseFactory(databaseFactoryFfi, inMemoryDatabasePath);
    await store.db;
  });
  tearDown(() async => (await store.db).close());

  ChatMessage message(String id, {String? group, String? session, String content = '原内容'}) => ChatMessage(
        id: id, sessionId: session, groupId: group, role: 'assistant', content: content, createdAt: 100,
      );

  test('替换回复保留消息 id、顺序和时间；空回包、并发修改或删除不覆盖', () async {
    final original = message('m1', group: 'g');
    await store.insertMessage(original);
    await store.insertMessage(message('m2', group: 'g'));
    expect(await store.replaceAssistantReply(original, '  ', '仅思考'), isFalse);
    expect((await store.getMessage('m1'))?.content, original.content);
    expect(await store.replaceAssistantReply(original, '新回复', '思考正文'), isTrue);
    final result = await store.getMessage('m1');
    expect(result?.content, '新回复');
    expect(result?.reasoning, '思考正文');
    expect(result?.createdAt, original.createdAt);
    expect((await store.messageSliceForGroup('g', 0, 10)).map((m) => m.id), ['m1', 'm2']);
    expect(await store.replaceAssistantReply(original, '过期结果', ''), isFalse);
    await store.deleteMessage('m1');
    expect(await store.replaceAssistantReply(result!, '过期结果', ''), isFalse);
    expect(await store.getMessage('m1'), isNull);
  });

  test('搜索正确区分首条、同一时刻的下一条、异会话和已删除的目标', () async {
    await store.insertMessage(message('a', session: 's', content: '50% 下划线_ 反斜杠\\'));
    await store.insertMessage(message('b', session: 's', content: '500'));
    await store.insertMessage(message('c', group: 'g'));
    expect(await store.indexOfMessageForSession('s', 'a'), 0);
    expect(await store.indexOfMessageForSession('s', 'b'), 1);
    expect(await store.indexOfMessageForSession('s', 'c'), isNull);
    expect(await store.indexOfMessageForGroup('g', 'c'), 0);
    for (final term in ['%', '_', '\\']) {
      expect((await store.searchMessages(sessionId: 's', words: [term])).map((m) => m.id), ['a']);
    }
    await store.deleteMessage('a');
    expect(await store.indexOfMessageForSession('s', 'a'), isNull);
    expect(await store.indexOfMessageForSession('s', 'b'), 0);
  });

  test('角色删除事务失败会回滚；成功时只清理精确匹配的群内记忆', () async {
    await store.upsertCharacter(Character(id: '42', name: '待删'));
    await store.upsertGroup(ChatGroup(id: '7', name: '群聊', memberIds: ['42', '43']));
    await store.upsertMemory(MemoryItem(id: 'target', characterId: 'group_7_char_42', content: '角色记忆'));
    await store.upsertMemory(MemoryItem(id: 'other', characterId: 'group_7XcharY42', content: '无关记忆'));
    final db = await store.db;
    await db.execute("CREATE TRIGGER block_delete BEFORE DELETE ON characters BEGIN SELECT RAISE(ABORT, 'test rollback'); END;");
    await expectLater(store.deleteCharacter('42'), throwsA(isA<Exception>()));
    expect((await store.getGroups()).single.memberIds, ['42', '43']);
    expect(await store.getMemories('group_7_char_42'), hasLength(1));
    await db.execute('DROP TRIGGER block_delete');
    await store.deleteCharacter('42');
    expect((await store.getGroups()).single.memberIds, ['43']);
    expect(await store.getMemories('group_7_char_42'), isEmpty);
    expect(await store.getMemories('group_7XcharY42'), hasLength(1));
  });
}
