import 'package:flutter_test/flutter_test.dart';

import 'package:dsh_flutter/dsh/models.dart';

void main() {
  test('messageText 只取 text 块', () {
    final text = messageText({
      'role': 'assistant',
      'content': [
        {'type': 'text', 'text': 'Hello '},
        {'type': 'image', 'data': 'xxx'},
        {'type': 'text', 'text': 'World'},
      ],
    });
    expect(text, 'Hello World');
  });

  test('chunkText 区分正文与思考', () {
    expect(chunkText({'type': 'text-delta', 'text': 'hi'}), ('hi', false));
    expect(chunkText({'type': 'reasoning-delta', 'text': 'think'}), ('think', true));
    expect(chunkText({'type': 'block-start'}), ('', false));
  });

  test('SessionEvent 从信封解析', () {
    final e = SessionEvent.fromEnvelope({
      'type': 'event',
      'event': {'type': 'user/message', 'seq': 7, 'time': 100, 'data': <String, dynamic>{}},
    });
    expect(e.type, 'user/message');
    expect(e.seq, 7);
  });
}
