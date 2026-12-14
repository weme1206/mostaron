import 'package:flutter_test/flutter_test.dart';
import 'package:mostaron/src/models/models.dart';
import 'package:mostaron/src/services/prompt_builder.dart';
import 'package:mostaron/src/services/settings_resolver.dart';
import 'package:mostaron/src/utils/attachment_text.dart';

EffectiveSettings _eff({bool memoryEnabled = true, bool realSense = false}) => EffectiveSettings(
      contextTurns: 20,
      memoryEnabled: memoryEnabled,
      memoryAutoPrune: true,
      memoryLimit: 100,
      realSense: realSense,
      autoMemoryEvery: 6,
      memoryCompressCountRatio: 0.2,
      memoryCompressKeepRatio: 0.5,
      userName: '玩家',
      userGender: '男',
      userRelation: '朋友',
      userBackground: '',
    );

Character _char() => Character(id: 'c1', name: '小满');

void main() {
  test('重新生成旧回复只使用该回复之前的真实对话', () {
    ChatMessage msg(String id, String role) => ChatMessage(id: id, role: role, content: id, createdAt: 1);
    final history = [msg('future', 'user'), msg('original', 'assistant'),
      msg('failure', 'error'), msg('question', 'user'), msg('earlier', 'assistant')];
    expect(PromptBuilder.conversationHistory(history, beforeId: 'original').map((m) => m.id),
        ['earlier', 'question']);
    expect(PromptBuilder.conversationHistory(history, beforeId: 'missing'), isEmpty);
  });

  test('现实时间在单聊和群聊默认跟随主设置，也能按角色覆盖', () {
    final group = ChatGroup(id: 'g', name: '群');
    for (final main in [true, false]) {
      final app = AppSettings(realSense: main);
      expect(resolveCharacter(app, _char()).realSense, main);
      expect(resolveGroupMember(app, group, _char()).realSense, main);
      final custom = Character(id: 'c', name: '覆盖', settings: {'real_sense': !main, 'memory_enabled': false});
      expect(resolveCharacter(app, custom).realSense, !main);
      expect(resolveGroupMember(app, group, custom).realSense, !main);
      expect(resolveGroupMember(app, group, custom).memoryEnabled, isFalse);
    }
  });

  group('记忆注入开关', () {
    final memories = [
      MemoryItem(id: 'm1', content: '玩家怕黑', pinned: true),
      MemoryItem(id: 'm2', content: '玩家爱喝冰美式'),
    ];

    String build({required bool enabled}) => PromptBuilder.buildSystemPrompt(
          character: _char(),
          eff: _eff(memoryEnabled: enabled),
          worldbook: const [],
          memories: memories,
          recentText: '',
        );

    test('关闭后提示词里不再出现任何记忆', () {
      final s = build(enabled: false);
      expect(s, isNot(contains('长期记忆')));
      expect(s, isNot(contains('相关记忆')));
      expect(s, isNot(contains('玩家怕黑')));
      expect(s, isNot(contains('玩家爱喝冰美式')));
    });

    test('开启后置顶记忆只出现一次（不再被"相关记忆"重复注入）', () {
      final s = build(enabled: true);
      expect(s, contains('长期记忆'));
      expect(s, contains('相关记忆'));
      expect(s, contains('玩家爱喝冰美式'));
      // 置顶条目只在 AGENTS.md 段落出现一次
      expect('玩家怕黑'.allMatches(s).length, 1);
    });
  });

  group('现实时间注入', () {
    test('开启时带年月日与具体时间，且不再夹带说教', () {
      final s = PromptBuilder.buildSystemPrompt(
        character: _char(),
        eff: _eff(realSense: true),
        worldbook: const [],
        memories: const [],
        recentText: '',
      );
      expect(s, contains('### 现实世界时间'));
      expect(s, contains('现在是 '));
      expect(s, isNot(contains('不要复述这段设定本身')));
    });

    test('关闭时完全不出现', () {
      final s = PromptBuilder.buildSystemPrompt(
        character: _char(),
        eff: _eff(realSense: false),
        worldbook: const [],
        memories: const [],
        recentText: '',
      );
      expect(s, isNot(contains('现实世界时间')));
    });
  });

  group('主页消息预览', () {
    test('图片标记换成 [图片]，不暴露本地路径', () {
      final p = previewOfContent('［图片：/data/user/0/com.mostaron/files/picked/a_1.jpg］\n看这个');
      expect(p, '[图片] 看这个');
      expect(p, isNot(contains('/data/user/0')));
    });

    test('文件标记换成 [文件]', () {
      expect(previewOfContent('［文件：/sdcard/notes.txt］'), '[文件]');
    });
  });
}
