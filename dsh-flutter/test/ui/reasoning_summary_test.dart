/// 思考块折叠摘要的算法证据 —— 逐行对照原版 ReasoningRow.tsx / reasoning-text.ts。
///
/// 这两个函数决定「折叠时那一行显示什么」，是观感的核心：
///   * 流式中取**最新一个完整段落的首行**（摘要会随流式推进换行）；
///   * 已结束取第一行；
///   * `<signature>…</signature>` 前缀要剥掉（模型签名不是给用户看的）。
///
/// 早先的实现只取第一行且不剥 signature，摘要永远不动 —— 观感就是
/// 「思考一下全出来了」，与这些断言冲突。
library;

import 'package:dsh_flutter/ui/chat_row.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('reasoningText：剥 <signature> 前缀', () {
    test('不含 signature 时原样返回', () {
      expect(reasoningText('普通思考内容'), '普通思考内容');
    });

    test('首字符不是 < 时原样返回', () {
      expect(reasoningText('a<b>c'), 'a<b>c');
    });

    test('是不完整的开标签时返回空串（还没收到可显示内容）', () {
      expect(reasoningText('<sign'), '');
      expect(reasoningText('<signature>'), '');
    });

    test('没有闭合标签时返回空串', () {
      expect(reasoningText('<signature>abc'), '');
    });

    test('有闭合标签时跳过它和其后换行', () {
      expect(reasoningText('<signature>SIG</signature>正文'), '正文');
      expect(reasoningText('<signature>SIG</signature>\n正文'), '正文');
      // while 循环会**连续**吃掉所有换行（跳过 \n 后下一轮再判仍是 \n 继续跳），
      // 所以连续多个换行也全被吞掉 —— 这是原版行为，不是 bug。
      expect(reasoningText('<signature>SIG</signature>\n\n正文'), '正文');
      expect(reasoningText('<signature>SIG</signature>\n\n\n正文'), '正文');
      expect(reasoningText('<signature>SIG</signature>\r\n正文'), '正文');
    });
  });

  group('latestCompletedParagraphFirstLine：流式摘要取最新完整段落首行', () {
    test('只有一个未完成段落时返回空（该段落不算）', () {
      // 没有空行分隔 -> 唯一段落还没"完成"
      expect(latestCompletedParagraphFirstLine('第一段还在写'), '');
    });

    test('一个完整段落 + 一个未完成段落：取完整段落的首行', () {
      const String t = '甲段首行\n甲段第二行\n\n乙段还在写';
      expect(latestCompletedParagraphFirstLine(t), '甲段首行');
    });

    test('两个完整段落：取最新那个的首行（关键：不是第一个）', () {
      const String t = '甲段首行\n甲段二\n\n乙段首行\n乙段二\n\n丙段未完成';
      expect(latestCompletedParagraphFirstLine(t), '乙段首行');
    });

    test('多空行也算段落分隔', () {
      const String t = '甲\n\n\n乙未完成';
      expect(latestCompletedParagraphFirstLine(t), '甲');
    });

    test('首行为空白时会跳过，取下一个非空首行', () {
      const String t = '\n\n甲段首行\n\n乙未完成';
      // 第一个段落首行为空 -> 不采用；甲段是完整的
      expect(latestCompletedParagraphFirstLine(t), '甲段首行');
    });
  });

  group('firstLine：已结束的块取第一行', () {
    test('取第一行', () {
      expect(firstLine('第一行\n第二行'), '第一行');
    });

    test('没有换行时返回整段', () {
      expect(firstLine('只有一行'), '只有一行');
    });
  });
}
