import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mostaron/src/services/api_client.dart';

void main() {
  const url = 'http://localhost';
  ApiClient mock(String response) {
    final api = ApiClient(client: MockClient((_) async => http.Response(response, 200)));
    addTearDown(api.close);
    return api;
  }

  Stream<ChatDelta> stream(ApiClient api, {bool strict = true}) => api.streamChat(
        baseUrl: url, apiKey: '', model: 'mock', messages: const [], requireCompletion: strict,
      );

  const chunk = 'data: {"choices":[{"delta":{"content":"new"}}]}\n\n';

  test('流在半句后断开时，重生成不能把半句当完整回复', () async {
    await expectLater(stream(mock(chunk)).toList(), throwsA(isA<ApiException>()));
    expect((await stream(mock(chunk), strict: false).toList()).single.content, 'new');
  });

  test('接受 DONE 和 finish_reason 两种完成信号', () async {
    for (final end in ['data: [DONE]\n\n', 'data: {"choices":[{"finish_reason":"stop","delta":{}}]}\n\n']) {
      expect((await stream(mock(chunk + end)).toList()).single.content, 'new');
    }
  });

  test('HTTP 200 的 SSE 错误事件会报告，不会被吞掉', () async {
    final api = mock('data: {"error":{"message":"upstream failed"}}\n\n');
    await expectLater(stream(api).toList(), throwsA(isA<ApiException>().having((e) => e.message, 'message', 'upstream failed')));
  });

  test('非流式只有思考时，不把思考冒充重生成的正文', () async {
    final api = mock('{"choices":[{"message":{"content":"","reasoning_content":"thinking"}}]}');
    final result = await api.completeChatFull(baseUrl: url, apiKey: '', model: 'mock', messages: const [], useReasoningFallback: false);
    expect(result.content, isEmpty);
    expect(result.reasoning, 'thinking');
  });
  test('记忆费用读取接口实际用量', () async {
    final api = mock('{"usage":{"total_tokens":234},"choices":[{"message":{"content":"[]"}}]}');
    int? used;
    await api.completeChatFull(baseUrl:url,apiKey:'',model:'mock',messages:const[],onUsage:(v)=>used=v);
    expect(used,234);
  });
}
