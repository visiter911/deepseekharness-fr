// SPDX-License-Identifier: Apache-2.0
// test/controls.test.js —— 基础控件（第一批）的宿主树断言。
//
// 断言口径与原版一致：type 是什么、className 里的 CSS module 局部名对不对、
// data-* / aria-* 标记是否落在正确位置。类名用 <Module>_<local> 形态断言，
// local 名与原版 .module.css 一一对应（generate.mjs 从构建产物提取）。
'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const { loadShims, renderComponent, textOf, findAll, byType, classesOf } = require('./_harness.js');

const shims = loadShims();
const { React, Reconciler, api } = shims;

/// 渲染一个组件并取宿主树。
const draw = (component, props) => renderComponent(React, Reconciler, component, props);

/// className 里是否包含某个 module 的 local 类。
const hasClass = (node, className) => classesOf(node).includes(className);

// ---------------------------------------------------------------- Button

test('Button: 默认 ghost/md，class 是 Button_button/ghost/md', () => {
  const tree = draw(api.Button, { children: 'Save' });
  assert.equal(tree.type, 'button');
  assert.equal(tree.props.type, 'button');
  assert.ok(hasClass(tree, 'Button_button'));
  assert.ok(hasClass(tree, 'Button_ghost'));
  assert.ok(hasClass(tree, 'Button_md'));
  assert.equal(textOf(tree), 'Save');
});

test('Button: primary + sm 与 icon 槽', () => {
  const tree = draw(api.Button, { variant: 'primary', size: 'sm', icon: React.createElement('i', null, 'x'), children: 'Go' });
  assert.ok(hasClass(tree, 'Button_primary'));
  assert.ok(hasClass(tree, 'Button_sm'));
  const icon = tree.children[0];
  assert.equal(icon.type, 'span');
  assert.ok(hasClass(icon, 'Button_icon'));
  assert.equal(textOf(tree), 'xGo');
});

test('Button: 原生属性透传（disabled / onClick）', () => {
  const onClick = () => {};
  const tree = draw(api.Button, { disabled: true, onClick, children: 'No' });
  assert.equal(tree.props.disabled, true);
  assert.equal(typeof tree.props.onClick, 'function');
});

// ---------------------------------------------------------------- Pill / Tag

test('Pill: 没有 onClick 时是 span，带 Pill_pill', () => {
  const tree = draw(api.Pill, { active: true, children: 'All' });
  assert.equal(tree.type, 'span');
  assert.ok(hasClass(tree, 'Pill_pill'));
  assert.ok(hasClass(tree, 'Pill_active'));
  assert.equal(tree.props.onClick, undefined);
});

test('Pill: 有 onClick 时是 button + interactive', () => {
  const tree = draw(api.Pill, { onClick: () => {}, children: 'Tab' });
  assert.equal(tree.type, 'button');
  assert.equal(tree.props.type, 'button');
  assert.ok(hasClass(tree, 'Pill_interactive'));
});

test('Tag: span + data-tone，默认 outline', () => {
  const tree = draw(api.Tag, { children: 'beta' });
  assert.equal(tree.type, 'span');
  assert.ok(hasClass(tree, 'Tag_tag'));
  assert.equal(tree.props['data-tone'], 'outline');
  assert.equal(textOf(tree), 'beta');
});

test('Tag: tone 透传到 data-tone', () => {
  const tree = draw(api.Tag, { tone: 'danger', children: '!' });
  assert.equal(tree.props['data-tone'], 'danger');
});

// ---------------------------------------------------------------- Switch / Checkbox / Input

test('Switch: button[role=switch] + aria-checked + thumb', () => {
  const tree = draw(api.Switch, { checked: true, onChange: () => {}, label: 'Enable' });
  assert.equal(tree.type, 'button');
  assert.equal(tree.props.role, 'switch');
  assert.equal(tree.props['aria-checked'], true);
  assert.equal(tree.props['aria-label'], 'Enable');
  assert.ok(hasClass(tree, 'Switch_switch'));
  const thumb = tree.children[0];
  assert.equal(thumb.type, 'span');
  assert.ok(hasClass(thumb, 'Switch_thumb'));
});

test('Switch: 点击回调收到取反后的状态', () => {
  const seen = [];
  const tree = draw(api.Switch, { checked: false, onChange: (next) => seen.push(next), label: 'x' });
  tree.props.onClick();
  assert.deepEqual(seen, [true]);
});

test('Checkbox: label 包住 input 与勾选层', () => {
  const tree = draw(api.Checkbox, { checked: true, onChange: () => {}, label: 'Remember' });
  assert.equal(tree.type, 'label');
  assert.ok(hasClass(tree, 'Checkbox_checkbox'));
  const input = findAll(tree, (node) => node.type === 'input')[0];
  assert.ok(input !== undefined, '有原生 input');
  assert.equal(input.props.type, 'checkbox');
  assert.equal(input.props.checked, true);
  const mark = findAll(tree, (node) => hasClass(node, 'Checkbox_mark'))[0];
  assert.ok(mark !== undefined, '有勾选层');
  assert.equal(textOf(tree), 'Remember');
});

test('Checkbox: onChange 从事件里取 checked', () => {
  const seen = [];
  const tree = draw(api.Checkbox, { checked: false, onChange: (next) => seen.push(next), label: 'x' });
  const input = findAll(tree, (node) => node.type === 'input')[0];
  input.props.onChange({ target: { checked: true } });
  assert.deepEqual(seen, [true]);
});

test('Input: span.wrap 包 input，属性透传', () => {
  const tree = draw(api.Input, { value: 'abc', placeholder: 'Search', onChange: () => {} });
  assert.equal(tree.type, 'span');
  assert.ok(hasClass(tree, 'Input_wrap'));
  const input = findAll(tree, (node) => node.type === 'input')[0];
  assert.ok(hasClass(input, 'Input_input'));
  assert.equal(input.props.value, 'abc');
  assert.equal(input.props.placeholder, 'Search');
});

test('Input: icon 槽只在给图标时出现', () => {
  const withIcon = draw(api.Input, { icon: React.createElement('i', null), value: '' });
  assert.equal(byType(withIcon, 'span').some((node) => hasClass(node, 'Input_icon')), true);
  const without = draw(api.Input, { value: '' });
  assert.equal(byType(without, 'span').some((node) => hasClass(node, 'Input_icon')), false);
});

// ---------------------------------------------------------------- InlineEditor

test('InlineEditor: textarea + aria-label + 类名', () => {
  const tree = draw(api.InlineEditor, { value: 'draft', label: 'Message', onChange: () => {}, onSave: () => {}, onCancel: () => {} });
  assert.equal(tree.type, 'textarea');
  assert.equal(tree.props['aria-label'], 'Message');
  assert.equal(tree.props.value, 'draft');
  assert.ok(hasClass(tree, 'InlineEditor_editor'));
});

test('InlineEditor: Enter 保存、Shift+Enter 不保存、Escape 取消', () => {
  const events = [];
  const tree = draw(api.InlineEditor, {
    value: '', label: 'x',
    onChange: () => {}, onSave: () => events.push('save'), onCancel: () => events.push('cancel'),
  });
  tree.props.onKeyDown({ key: 'Enter', shiftKey: false, preventDefault() {} });
  tree.props.onKeyDown({ key: 'Enter', shiftKey: true, preventDefault() {} });
  tree.props.onKeyDown({ key: 'Escape', preventDefault() {} });
  assert.deepEqual(events, ['save', 'cancel']);
});

test('InlineEditor: IME 组合中的 Enter 不保存', () => {
  const events = [];
  const tree = draw(api.InlineEditor, { value: '', label: 'x', onChange: () => {}, onSave: () => events.push('save'), onCancel: () => {} });
  tree.props.onKeyDown({ key: 'Enter', keyCode: 229, shiftKey: false, preventDefault() {} });
  assert.deepEqual(events, []);
});

// ---------------------------------------------------------------- Segmented*

test('SegmentedControl: role=tablist + indicator + 每个 option 一个 tab', () => {
  const options = [{ value: 'a', label: 'A' }, { value: 'b', label: 'B' }];
  const tree = draw(api.SegmentedControl, { id: 'm', value: 'a', options, onChange: () => {}, label: 'Mode' });
  assert.equal(tree.type, 'div');
  assert.equal(tree.props.role, 'tablist');
  assert.equal(tree.props['aria-label'], 'Mode');
  assert.ok(hasClass(tree, 'SegmentedControl_control'));
  assert.equal(tree.props.style['--dsh-segment-count'], '2');
  assert.equal(tree.props.style['--dsh-segment-index'], '0');
  const tabs = findAll(tree, (node) => node.props !== undefined && node.props.role === 'tab');
  assert.equal(tabs.length, 2);
  assert.equal(tabs[0].props['aria-selected'], true);
  assert.equal(tabs[0].props.id, 'm-a');
  assert.equal(tabs[0].props['aria-controls'], 'm-a-panel');
  assert.equal(tabs[1].props.tabIndex, -1);
});

test('SegmentedControl: 方向键走位并只在值变化时回调', () => {
  const seen = [];
  const options = [{ value: 'a', label: 'A' }, { value: 'b', label: 'B' }, { value: 'c', label: 'C', disabled: true }];
  const tree = draw(api.SegmentedControl, { id: 'm', value: 'a', options, onChange: (next) => seen.push(next), label: 'Mode' });
  const tabs = findAll(tree, (node) => node.props !== undefined && node.props.role === 'tab');
  tabs[0].props.onKeyDown({ key: 'ArrowRight', preventDefault() {} });
  tabs[0].props.onKeyDown({ key: 'ArrowLeft', preventDefault() {} });
  assert.deepEqual(seen, ['b', 'b'], 'ArrowLeft 跳过 disabled 的 c 绕回 b');
});

test('SegmentedTabs: grid 模板 + Pill 行 + data-size', () => {
  const items = [
    { value: 'a', label: 'A', id: 't-a', panelId: 'p-a' },
    { value: 'b', label: 'B', id: 't-b', panelId: 'p-b' },
  ];
  const tree = draw(api.SegmentedTabs, { items, value: 'b', onChange: () => {}, label: 'Views', size: 'sm' });
  assert.equal(tree.props.role, 'tablist');
  assert.equal(tree.props['data-size'], 'sm');
  assert.ok(hasClass(tree, 'SegmentedTabs_tabs'));
  assert.match(tree.props.style.gridTemplateColumns, /minmax\(0, 1fr\)/);
  const pills = findAll(tree, (node) => node.props !== undefined && node.props.role === 'tab');
  assert.equal(pills.length, 2);
  assert.ok(hasClass(pills[0], 'Pill_pill'));
  assert.ok(hasClass(pills[0], 'SegmentedTabs_tab'));
  assert.equal(pills[1].props['aria-selected'], true);
});

// ---------------------------------------------------------------- StateDot

test('StateDot: 实心态是 span.dot[data-state] + 尺寸', () => {
  const tree = draw(api.StateDot, { state: 'done' });
  assert.equal(tree.type, 'span');
  assert.equal(tree.props['data-state'], 'done');
  assert.equal(tree.props['aria-hidden'], 'true');
  assert.ok(hasClass(tree, 'StateDot_dot'));
  assert.deepEqual(tree.props.style, { width: 10, height: 10 });
});

test('StateDot: ongoing 是环形 svg（14px 默认）', () => {
  const tree = draw(api.StateDot, { state: 'ongoing' });
  assert.equal(tree.type, 'svg');
  assert.equal(tree.props['data-state'], 'ongoing');
  assert.equal(tree.props.width, 14);
  assert.ok(hasClass(tree, 'StateDot_spinner'));
  const circles = byType(tree, 'circle');
  assert.equal(circles.length, 2);
});

test('StateDot: step 外观在 done 时带勾', () => {
  const tree = draw(api.StateDot, { state: 'done', appearance: 'step' });
  assert.ok(hasClass(tree, 'StateDot_step'));
  const svgs = byType(tree, 'svg');
  assert.equal(svgs.length, 1, 'step+done 渲染勾图标');
});

// ---------------------------------------------------------------- DisclosureRow

test('DisclosureRow: 收起态结构（root/header/row/leading/title）', () => {
  const tree = draw(api.DisclosureRow, {
    icon: React.createElement('i', null), title: 'Steps', open: false, expandable: true, onToggle: () => {},
  });
  assert.ok(hasClass(tree, 'DisclosureRow_root'));
  assert.equal(tree.props['data-open'], undefined);
  const header = findAll(tree, (node) => node.props['data-disclosure-header'] === true)[0];
  assert.ok(header !== undefined);
  assert.ok(hasClass(header, 'DisclosureRow_header'));
  const row = findAll(tree, (node) => node.props['data-disclosure-row'] === true)[0];
  assert.ok(hasClass(row, 'DisclosureRow_row'));
  const leading = findAll(tree, (node) => hasClass(node, 'DisclosureRow_leading'))[0];
  assert.equal(leading.type, 'button', 'expandable 且不是整行点击时，leading 是按钮');
  assert.ok(findAll(tree, (node) => hasClass(node, 'DisclosureRow_title')).length === 1);
});

test('DisclosureRow: 展开态输出 children 并标记 data-open', () => {
  const tree = draw(api.DisclosureRow, {
    icon: null, title: 'Steps', open: true, expandable: false, onToggle: () => {},
    children: React.createElement('div', { className: 'body' }, 'content'),
  });
  assert.equal(tree.props['data-open'], true);
  assert.equal(byType(tree, 'div').some((node) => classesOf(node).includes('body')), true);
});

test('DisclosureRow: expandOnRowClick 时整行是 button 语义且点击触发 onToggle', () => {
  let toggled = 0;
  const tree = draw(api.DisclosureRow, {
    icon: null, title: 'Steps', open: false, expandable: true, expandOnRowClick: true,
    onToggle: () => { toggled += 1; },
  });
  const row = findAll(tree, (node) => node.props['data-disclosure-row'] === true)[0];
  assert.equal(row.props.role, 'button');
  assert.equal(row.props['data-expandable'], true);
  row.props.onClick();
  assert.equal(toggled, 1);
});

// ---------------------------------------------------------------- TextShimmer

test('TextShimmer: 非活动时只有内容层', () => {
  const tree = draw(api.TextShimmer, { children: 'Loading' });
  assert.equal(tree.type, 'span');
  assert.ok(hasClass(tree, 'TextShimmer_root'));
  assert.equal(tree.props['data-shimmer'], undefined);
  assert.ok(findAll(tree, (node) => hasClass(node, 'TextShimmer_content')).length === 1);
  assert.equal(findAll(tree, (node) => hasClass(node, 'TextShimmer_decoration')).length, 0);
  assert.equal(textOf(tree), 'Loading');
});

test('TextShimmer: 活动时多一层装饰副本', () => {
  const tree = draw(api.TextShimmer, { children: 'Loading', active: true });
  assert.equal(tree.props['data-shimmer'], true);
  assert.equal(findAll(tree, (node) => hasClass(node, 'TextShimmer_decoration')).length, 1);
  assert.equal(findAll(tree, (node) => hasClass(node, 'TextShimmer_sweep')).length, 1);
  assert.equal(findAll(tree, (node) => hasClass(node, 'TextShimmer_highlight')).length, 1);
});

// ---------------------------------------------------------------- Marquee / ShortcutKeys

test('MarqueeText: 外层 text + 内层 travel', () => {
  const tree = draw(api.MarqueeText, { children: 'a very long name' });
  assert.equal(tree.type, 'span');
  assert.ok(hasClass(tree, 'Marquee_text'));
  const inner = tree.children[0];
  assert.ok(hasClass(inner, 'Marquee_travel'));
  assert.equal(textOf(tree), 'a very long name');
});

test('useHoverMarquee: 返回稳定的进入/离开处理器', () => {
  const handle = api.useHoverMarquee({ current: null });
  assert.equal(typeof handle.onPointerEnter, 'function');
  assert.equal(typeof handle.onPointerLeave, 'function');
});

test('ShortcutKeys: kbd 列表 + 分隔符类名', () => {
  const tree = draw(api.ShortcutKeys, { keys: ['Ctrl', '+', 'K'] });
  assert.ok(hasClass(tree, 'ShortcutKeys_keys'));
  const caps = byType(tree, 'kbd');
  assert.equal(caps.length, 3);
  assert.ok(hasClass(caps[1], 'ShortcutKeys_separator'));
  assert.ok(hasClass(caps[0], 'ShortcutKeys_key'));
  assert.equal(textOf(tree), 'Ctrl+K');
});

test('ShortcutKeys: tooltip 变体在含 + 时合并成一颗键帽', () => {
  const tree = draw(api.ShortcutKeys, { keys: ['Cmd', '+', 'K'], variant: 'tooltip' });
  assert.ok(hasClass(tree, 'ShortcutKeys_tooltip'));
  assert.ok(hasClass(tree, 'ShortcutKeys_joined'));
});

// ---------------------------------------------------------------- Tooltip

test('Tooltip: 锚点带 data-tooltip / data-tooltip-side，默认不输出气泡', () => {
  const tree = draw(api.Tooltip, { label: 'Copy path', children: React.createElement('button', null, 'copy') });
  assert.equal(tree.type, 'button');
  assert.equal(tree.props['data-tooltip'], 'Copy path');
  assert.equal(tree.props['data-tooltip-side'], 'right');
  assert.equal(findAll(tree, (node) => node.props.role === 'tooltip').length, 0);
});

test('Tooltip: open 时输出气泡（side/label/keycaps）', () => {
  const tree = draw(api.Tooltip, {
    label: 'Copy path', side: 'bottom', open: true, shortcutKeys: ['Ctrl', 'C'],
    children: React.createElement('button', null, 'copy'),
  });
  const bubble = findAll(tree, (node) => node.props.role === 'tooltip')[0];
  assert.ok(bubble !== undefined);
  assert.ok(hasClass(bubble, 'Tooltip_bubble'));
  assert.equal(bubble.props['data-side'], 'bottom');
  assert.equal(bubble.props['data-has-shortcut'], true);
  assert.ok(findAll(bubble, (node) => hasClass(node, 'Tooltip_label')).length === 1);
});

test('Tooltip: disabled 时不写 data-tooltip', () => {
  const tree = draw(api.Tooltip, { label: 'x', disabled: true, children: React.createElement('b', null) });
  assert.equal(tree.props['data-tooltip'], undefined);
});

// ---------------------------------------------------------------- Modal / RiskConfirmation

test('Modal: 关闭时不渲染（根节点是空 fragment）', () => {
  const tree = draw(api.Modal, { open: false, onClose: () => {}, title: 'x' });
  assert.equal(tree.type, '#fragment');
  assert.deepEqual(tree.children, []);
  assert.equal(findAll(tree, (node) => hasClass(node, 'Modal_root')).length, 0);
});

test('Modal: 打开时 root/mask/dialog + 默认头与关闭按钮', () => {
  const tree = draw(api.Modal, {
    open: true, onClose: () => {}, title: 'Create goal', closeLabel: 'Close',
    description: 'desc', children: React.createElement('p', null, 'body'), footer: React.createElement('div', null, 'footer'),
  });
  assert.ok(hasClass(tree, 'Modal_root'));
  assert.equal(tree.props['data-modal'], true);
  const mask = findAll(tree, (node) => hasClass(node, 'Modal_mask'))[0];
  assert.ok(mask !== undefined);
  assert.equal(mask.props['aria-hidden'], 'true');
  const dialog = findAll(tree, (node) => node.props.role === 'dialog')[0];
  assert.equal(dialog.props['aria-modal'], 'true');
  assert.equal(dialog.props['aria-label'], 'Create goal');
  assert.ok(hasClass(dialog, 'Modal_dialog'));
  assert.ok(findAll(tree, (node) => hasClass(node, 'Modal_header')).length === 1);
  assert.ok(findAll(tree, (node) => hasClass(node, 'Modal_description')).length === 1);
  assert.ok(findAll(tree, (node) => hasClass(node, 'Modal_body')).length === 1);
  assert.ok(findAll(tree, (node) => hasClass(node, 'Modal_footer')).length === 1);
  const close = findAll(tree, (node) => node.props['aria-label'] === 'Close')[0];
  assert.ok(hasClass(close, 'Modal_close'));
});

test('Modal: tone=warning 给标题加警告图标与 warning 类', () => {
  const tree = draw(api.Modal, { open: true, onClose: () => {}, title: 'Careful', closeLabel: 'x', tone: 'warning' });
  const dialog = findAll(tree, (node) => node.props.role === 'dialog')[0];
  assert.ok(hasClass(dialog, 'Modal_warning'));
  assert.ok(findAll(tree, (node) => hasClass(node, 'Modal_warningIcon')).length === 1);
});

test('Modal: headless 时不生成默认头/主体', () => {
  const tree = draw(api.Modal, { open: true, onClose: () => {}, title: 'Raw', headless: true, children: React.createElement('div', null, 'x') });
  assert.equal(findAll(tree, (node) => hasClass(node, 'Modal_header')).length, 0);
  assert.equal(findAll(tree, (node) => hasClass(node, 'Modal_body')).length, 0);
});

test('RiskConfirmation: 复选未勾选时确认按钮禁用', () => {
  const tree = draw(api.RiskConfirmation, {
    open: true, title: 'Delete?', description: 'This cannot be undone.', acknowledgeLabel: 'I understand',
    cancelLabel: 'Cancel', closeLabel: 'Close', confirmLabel: 'Delete', acknowledged: false,
    onAcknowledgedChange: () => {}, onCancel: () => {}, onConfirm: () => {},
  });
  const buttons = byType(tree, 'button');
  const confirm = buttons.filter((node) => textOf(node) === 'Delete')[0];
  assert.ok(confirm !== undefined, '有确认按钮');
  assert.equal(confirm.props.disabled, true);
  const cancel = buttons.filter((node) => textOf(node) === 'Cancel')[0];
  assert.ok(!cancel.props.disabled, '未禁用的按钮不写 disabled');
  assert.ok(findAll(tree, (node) => hasClass(node, 'Checkbox_checkbox')).length === 1);
});

// ---------------------------------------------------------------- Menu 家族

test('MenuSurface: surface + material + backing，compact 生效', () => {
  const tree = draw(api.MenuSurface, { compact: true, phase: 'enter', children: React.createElement('div', null, 'rows') });
  assert.ok(hasClass(tree, 'MenuSurface_surface'));
  assert.equal(tree.props['data-menu-material'], 'translucent');
  assert.equal(tree.props['data-menu-phase'], 'enter');
  assert.equal(findAll(tree, (node) => hasClass(node, 'MenuSurface_material')).length, 1);
  const backing = findAll(tree, (node) => node.props['data-menu-backing'] === true)[0];
  assert.ok(hasClass(backing, 'MenuSurface_backing'));
  assert.ok(hasClass(backing, 'MenuSurface_compact'));
});

test('MenuGroup: section[role=group] + heading + start 哨兵', () => {
  const tree = draw(api.MenuGroup, { label: 'Actions', children: React.createElement('div', null) });
  assert.equal(tree.type, 'section');
  assert.equal(tree.props.role, 'group');
  assert.equal(tree.props['data-menu-group'], true);
  assert.ok(hasClass(tree, 'MenuGroup_group'));
  assert.equal(findAll(tree, (node) => node.props['data-menu-group-heading'] === true).length, 1);
  assert.equal(findAll(tree, (node) => node.props['data-menu-group-start'] === true).length, 1);
});

test('MenuItemButton: role=menuitem + icon 列 + shortcut + 选中勾', () => {
  const tree = draw(api.MenuItemButton, {
    onSelect: () => {}, icon: React.createElement('i', null), shortcut: { keys: ['Ctrl', 'K'] },
    current: true, selected: false, children: 'Copy',
  });
  const button = findAll(tree, (node) => node.props.role === 'menuitem')[0];
  assert.ok(button !== undefined);
  assert.ok(hasClass(button, 'Menu_item'));
  assert.equal(button.props['aria-current'], 'page');
  assert.equal(button.props['aria-keyshortcuts'], undefined);
  assert.ok(findAll(button, (node) => hasClass(node, 'Menu_itemIcon')).length === 1);
  assert.ok(findAll(button, (node) => hasClass(node, 'Menu_shortcut')).length === 1);
});

test('MenuItemButton: disabled + disabledReason 保持可聚焦并给出描述', () => {
  const tree = draw(api.MenuItemButton, {
    onSelect: () => {}, disabled: true, disabledReason: 'Needs a workspace', children: 'Open',
  });
  const button = findAll(tree, (node) => node.props.role === 'menuitem')[0];
  assert.equal(button.props['aria-disabled'], true);
  assert.equal(button.props.disabled, false);
  assert.equal(typeof button.props['aria-describedby'], 'string');
  assert.equal(button.props.onClick, undefined);
});

test('Menu: 关着时只有锚点 wrapper；开着时输出 list[role=menu]', () => {
  const items = [
    { id: 'a', label: 'Alpha' },
    { type: 'separator', id: 's' },
    { id: 'b', label: 'Beta', shortcut: { keys: ['Ctrl', 'B'] } },
  ];
  const closed = draw(api.Menu, { open: false, onClose: () => {}, anchor: React.createElement('button', null, 'menu'), items });
  assert.ok(hasClass(closed, 'Menu_root'));
  assert.equal(findAll(closed, (node) => node.props.role === 'menu').length, 0);

  const open = draw(api.Menu, { open: true, onClose: () => {}, anchor: React.createElement('button', null, 'menu'), items });
  const list = findAll(open, (node) => node.props.role === 'menu')[0];
  assert.ok(list !== undefined);
  assert.ok(hasClass(list, 'Menu_list'));
  assert.ok(hasClass(list, 'MenuSurface_surface'));
  assert.ok(findAll(open, (node) => hasClass(node, 'Menu_viewport')).length === 1);
  assert.ok(findAll(open, (node) => node.props.role === 'separator').length === 1);
  const rows = findAll(open, (node) => node.props.role === 'menuitem');
  assert.equal(rows.length, 2);
});

test('Menu: footer 行输出在 footer 容器里', () => {
  const open = draw(api.Menu, {
    open: true, onClose: () => {}, anchor: null,
    items: [{ id: 'a', label: 'Alpha' }],
    footer: [{ id: 'z', label: 'Sign out' }],
  });
  const footer = findAll(open, (node) => hasClass(node, 'Menu_footer'))[0];
  assert.ok(footer !== undefined);
  assert.equal(textOf(footer), 'Sign out');
});

test('observeStickyMenuGroups: 返回可调用的清理函数', () => {
  const dispose = api.observeStickyMenuGroups({});
  assert.equal(typeof dispose, 'function');
  dispose();
});

// ---------------------------------------------------------------- HoverCard

test('HoverCard: 默认关闭只渲染锚点并带 data-hover-card', () => {
  const tree = draw(api.HoverCard, { anchor: React.createElement('span', null, 'file.ts'), content: 'preview' });
  assert.ok(hasClass(tree, 'HoverCard_root'));
  assert.equal(tree.props['data-hover-card'], 'closed');
  assert.equal(findAll(tree, (node) => hasClass(node, 'HoverCard_card')).length, 0);
});

test('HoverCard: open 时输出 card 与 portal 包裹', () => {
  const tree = draw(api.HoverCard, { anchor: null, content: 'preview', open: true });
  const card = findAll(tree, (node) => hasClass(node, 'HoverCard_card'))[0];
  assert.ok(card !== undefined);
  assert.ok(hasClass(card, 'HoverCard_compact'));
  assert.ok(findAll(tree, (node) => hasClass(node, 'HoverCard_portal')).length === 1);
  assert.equal(textOf(tree), 'preview');
});

test('HoverCardGroup: 容器 + data 标记，as=span 生效', () => {
  const tree = draw(api.HoverCardGroup, { as: 'span', className: 'list', children: React.createElement('i', null) });
  assert.equal(tree.type, 'span');
  assert.equal(tree.props['data-hover-card-group'], true);
  assert.equal(tree.props.className, 'list');
});

// ---------------------------------------------------------------- PathLabel / Toast / ConnectionIndicator

test('PathLabel: 目录与文件名分段 + title 是全路径', () => {
  const tree = draw(api.PathLabel, { path: 'src/pluginhost/host.cc' });
  assert.ok(hasClass(tree, 'PathLabel_path'));
  assert.equal(tree.props.title, 'src/pluginhost/host.cc');
  assert.equal(tree.props['data-path-label'], true);
  const directory = findAll(tree, (node) => hasClass(node, 'PathLabel_directory'))[0];
  assert.equal(textOf(directory), 'src/pluginhost/');
  const name = findAll(tree, (node) => hasClass(node, 'PathLabel_name'))[0];
  assert.equal(textOf(name), 'host.cc');
});

test('PathLabel: Windows 分隔符也认', () => {
  const tree = draw(api.PathLabel, { path: String.raw`C:\work\a.txt` });
  const name = findAll(tree, (node) => hasClass(node, 'PathLabel_name'))[0];
  assert.equal(textOf(name), 'a.txt');
});

test('Toast: role=alert + text + --dsh-toast-hold', () => {
  const tree = draw(api.Toast, { text: 'Saved', onDone: () => {} });
  assert.equal(tree.props.role, 'alert');
  assert.ok(hasClass(tree, 'Toast_toast'));
  assert.equal(tree.props.style['--dsh-toast-hold'], '3000ms');
  assert.equal(textOf(tree), 'Saved');
});

test('Toast: tone=success 用内置对勾；actions 渲染成按钮', () => {
  const tree = draw(api.Toast, {
    text: 'Removed', tone: 'success', onDone: () => {},
    actions: [{ label: 'Undo', prefix: 'or ', onClick: () => {} }],
  });
  assert.ok(findAll(tree, (node) => hasClass(node, 'Toast_success')).length === 1);
  const action = findAll(tree, (node) => node.props !== undefined && hasClass(node, 'Toast_action'))[0];
  assert.ok(action !== undefined);
  assert.equal(textOf(action), 'Undo');
  assert.equal(textOf(tree), 'Removedor Undo');
});

test('ConnectionIndicator: undefined 不渲染；connecting 带三个点', () => {
  const none = draw(api.ConnectionIndicator, {});
  assert.equal(none.type, '#fragment');
  assert.deepEqual(none.children, []);
  const tree = draw(api.ConnectionIndicator, {
    state: 'connecting', disconnectedLabel: 'Offline', connectingLabel: 'Retry',
    recoveredLabel: 'Back', reconnectActionLabel: 'Reconnect', restartActionLabel: 'Restart',
    onReconnect: () => {},
  });
  assert.equal(tree.type, 'button');
  assert.equal(tree.props['data-phase'], 'connecting');
  assert.equal(tree.props['aria-label'], 'Restart');
  assert.ok(hasClass(tree, 'ConnectionIndicator_warning'));
  assert.equal(findAll(tree, (node) => hasClass(node, 'ConnectionIndicator_dots')).length, 1);
});

test('ConnectionIndicator: recovered 是 role=status 的 success 条', () => {
  const tree = draw(api.ConnectionIndicator, {
    state: 'recovered', disconnectedLabel: 'Offline', connectingLabel: 'Retry',
    recoveredLabel: 'Back', reconnectActionLabel: 'Reconnect', restartActionLabel: 'Restart',
    onReconnect: () => {},
  });
  assert.equal(tree.props.role, 'status');
  assert.ok(hasClass(tree, 'ConnectionIndicator_success'));
  assert.equal(textOf(tree), 'Back');
});

// ---------------------------------------------------------------- 品牌

test('FishLogo: svg + viewBox + 单一 path', () => {
  const tree = draw(api.FishLogo, { size: 24 });
  assert.equal(tree.type, 'svg');
  assert.equal(tree.props.viewBox, '0 0 ' + api.FISH_LOGO_VIEWBOX.width + ' ' + api.FISH_LOGO_VIEWBOX.height);
  assert.equal(tree.props.width, 24);
  assert.equal(byType(tree, 'path').length, 1);
  assert.equal(byType(tree, 'path')[0].props.d, api.FISH_LOGO_PATH);
});

test('FishLogo: 高度按 viewBox 比例', () => {
  const tree = draw(api.FishLogo, { size: 48 });
  const expected = 48 * api.FISH_LOGO_VIEWBOX.height / api.FISH_LOGO_VIEWBOX.width;
  assert.equal(tree.props.height, expected);
});

test('BrandWordmark: includeMark 切换 viewBox 与宽度', () => {
  const withMark = draw(api.BrandWordmark, { size: 24 });
  assert.equal(withMark.props.viewBox, '0 0 182 24');
  assert.equal(withMark.props.width, 182);
  const bare = draw(api.BrandWordmark, { size: 24, includeMark: false });
  assert.equal(bare.props.viewBox, '26 0 156 24');
  assert.equal(bare.props.width, 156);
  assert.ok(byType(withMark, 'path').length >= 10);
});

// ---------------------------------------------------------------- 内容组件

test('UserMessageBubble: div.bubble + 透传属性', () => {
  const tree = draw(api.UserMessageBubble, { children: 'hi', 'data-x': 1 });
  assert.equal(tree.type, 'div');
  assert.ok(hasClass(tree, 'UserMessageBubble_bubble'));
  assert.equal(tree.props['data-x'], 1);
  assert.equal(textOf(tree), 'hi');
});

test('UserTextRun: span.plainRun 保留原文', () => {
  const tree = draw(api.UserTextRun, { text: '**not markdown**' });
  assert.ok(hasClass(tree, 'user-text_plainRun'));
  assert.equal(textOf(tree), '**not markdown**');
});

test('ReferenceChip: 无 onActivate 时是 span，有则 button', () => {
  const plain = draw(api.ReferenceChip, { appearance: 'folder', label: '@src', title: 'src/' });
  assert.equal(plain.type, 'span');
  assert.equal(plain.props['data-ref-chip'], 'folder');
  const active = draw(api.ReferenceChip, { appearance: 'skill', label: '/help', title: 'help', onActivate: () => {} });
  assert.equal(active.type, 'button');
  assert.ok(hasClass(active, 'user-text_slashChip'));
});

test('AnimatedRows: 容器带 rowKeys 与 ready 标记', () => {
  const tree = draw(api.AnimatedRows, { className: 'rows', rowKeys: ['a', 'b'], ready: true, resetKey: 'k', children: React.createElement('div') });
  assert.equal(tree.props['data-animated-rows'], true);
  assert.equal(tree.props['data-animated-ready'], true);
  assert.equal(tree.props['data-row-keys'], 'a b');
  assert.ok(classesOf(tree).includes('rows'));
});

test('QuotePreview: 引用正文与可选移除按钮', () => {
  const tree = draw(api.QuotePreview, { text: 'quoted', removal: { label: 'Remove quote', onRemove: () => {} } });
  assert.ok(hasClass(tree, 'QuotePreview_quote'));
  assert.equal(textOf(tree), 'quoted');
  const remove = findAll(tree, (node) => node.props !== undefined && node.props['aria-label'] === 'Remove quote')[0];
  assert.ok(remove !== undefined);
});

test('ZoomControls: 三个按钮 + 百分比 + 边界禁用', () => {
  const tree = draw(api.ZoomControls, {
    zoom: 1,
    labels: { controls: 'Zoom', menu: 'Zoom levels', out: 'Zoom out', into: 'Zoom in', value: (p) => p + '%' },
    onZoom: () => {},
  });
  const buttons = byType(tree, 'button');
  assert.equal(buttons.length, 3);
  assert.equal(textOf(buttons[1]), '100%');
  assert.equal(buttons[0].props.disabled, false);
  const atMin = draw(api.ZoomControls, {
    zoom: 0.25,
    labels: { controls: 'Zoom', menu: 'Zoom levels', out: 'Zoom out', into: 'Zoom in', value: (p) => p + '%' },
    onZoom: () => {},
  });
  assert.equal(byType(atMin, 'button')[0].props.disabled, true);
});
