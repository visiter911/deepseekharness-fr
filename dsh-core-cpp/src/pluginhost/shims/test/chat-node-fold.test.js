// SPDX-License-Identifier: Apache-2.0
// test/chat-node-fold.test.js —— 会话事件流 -> conversation.chat.node 的折叠。
//
// 数据来源是**真机抓的** session/messages：fixtures/chat-node-user.records.json
// 就是 emulator-5554 上 session-a19e320f-d707-4698-896b-1b270f123c98 的完整
// records（20 条：user/message、session/title、turn/start、4×(step/start,
// tool/call, tool/result, step/end)、assistant/message、turn/end、workspace/changes）。
// 因此下面的断言同时也是「折叠结果与设备上的真实事件流一致」的证据。
'use strict';

const assert = require('node:assert/strict');
const path = require('node:path');
const test = require('node:test');

const ctxData = require(path.join(__dirname, '..', 'ctx-data.js'));
const RECORDS = require(path.join(__dirname, 'fixtures', 'chat-node-user.records.json'));

const { foldChatNodes } = ctxData;

test('真实事件流：折叠出一个 user 节点，字段逐项对齐原版 UserMessageNode', () => {
  const folded = foldChatNodes(RECORDS, 'session-a19e320f');
  assert.ok(Array.isArray(folded.nodes.user), 'user 节点数组存在');
  assert.equal(folded.nodes.user.length, 1, '会话里只有一条人类输入');
  const node = folded.nodes.user[0];
  // 身份：本内核不写 data.id，用 seq 造稳定身份（key 走 conversationContextKey）。
  assert.equal(node.id, 'seq:0');
  assert.equal(node.key, '13:input-messageseq:0');
  assert.equal(node.kind, 'user');
  assert.equal(node.target, 'chat');
  assert.equal(node.visibility, 'visible');
  // 位置：与事件流一致（首条事件 seq=0）。
  assert.equal(node.anchorSeq, 0);
  assert.deepEqual(node.location, { kind: 'unresolved' });
  // payload：seq/time/content/source 全部来自真实事件，不重写。
  assert.equal(node.data.kind, 'user');
  assert.equal(node.data.seq, 0);
  assert.equal(node.data.time, 1795430698474);
  assert.deepEqual(node.data.content, [{ type: 'text', text: '列一下文件' }]);
  assert.deepEqual(node.data.source, { kind: 'user' });
});

test('真实事件流：未实现 kind 只报证据，不伪造节点', () => {
  const folded = foldChatNodes(RECORDS, 'session-a19e320f');
  // 事件流里确实有 assistant/message、tool/call、turn/start、turn/end。
  assert.equal(folded.evidence['assistant-step'], true);
  assert.equal(folded.evidence['tool-call'], true);
  assert.equal(folded.evidence['turn-process'], true);
  assert.equal(folded.evidence['turn-tail'], true);
  // 但没有折出任何非 user 节点。
  for (const kind of Object.keys(folded.nodes)) assert.equal(kind, 'user');
});

test('非人类输入不算 user 节点，但会留下 context 证据', () => {
  const records = [
    { type: 'event', event: { type: 'user/message', seq: 1, time: 10, data: { message: { role: 'user', content: [{ type: 'text', text: '注入' }] }, source: { kind: 'runtime-context' } } } },
    { type: 'event', event: { type: 'user/message', seq: 2, time: 11, data: { message: { role: 'user', content: [{ type: 'text', text: '续跑' }] }, source: { kind: 'goal', round: 2 } } } },
  ];
  const folded = foldChatNodes(records, 'sid');
  assert.equal(folded.nodes.user, undefined, '没有人类消息就没有 user 节点');
  assert.equal(folded.evidence.context, true);
});

test('compact-checkpoint 替换事件不是用户消息', () => {
  const records = [
    { type: 'event', event: { type: 'user/message', seq: 3, time: 12, data: { id: 'm1', role: 'user', content: [], source: { kind: 'compact-checkpoint' } } } },
  ];
  const folded = foldChatNodes(records, 'sid');
  assert.equal(folded.nodes.user, undefined);
});

test('显式 replace 的 surfaceOp 被排除，append 与缺失都接受', () => {
  const base = (seq, surfaceOp) => ({
    type: 'event',
    event: {
      type: 'user/message',
      seq,
      time: seq,
      ...(surfaceOp === undefined ? {} : { surfaceOp }),
      data: { id: 'm' + seq, role: 'user', content: [{ type: 'text', text: 't' + seq }], source: { kind: 'user' } },
    },
  });
  const folded = foldChatNodes([base(1, 'append'), base(2, undefined), base(3, { op: 'replace', start: 1, end: 2 })], 'sid');
  assert.deepEqual(folded.nodes.user.map(n => n.data.seq), [1, 2]);
});

test('真实会话日志形状（data 即 Message，带 id）直接用该 id 做身份', () => {
  const records = [
    { type: 'event', event: { type: 'user/message', seq: 7, time: 20, surfaceOp: 'append', data: { id: 'msg-abc', role: 'user', content: [{ type: 'text', text: 'hi' }], source: { kind: 'user' } } } },
  ];
  const folded = foldChatNodes(records, 'sid');
  const node = folded.nodes.user[0];
  assert.equal(node.id, 'msg-abc');
  assert.equal(node.data.messageId, 'msg-abc');
  assert.equal(node.key, '13:input-messagemsg-abc');
});

test('空/畸形输入不抛，返回空结果', () => {
  assert.deepEqual(foldChatNodes(null, 'sid'), { nodes: {}, evidence: {} });
  assert.deepEqual(foldChatNodes([], 'sid'), { nodes: {}, evidence: {} });
  assert.deepEqual(foldChatNodes([null, 1, 'x', {}], 'sid'), { nodes: {}, evidence: {} });
});
