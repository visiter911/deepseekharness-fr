// 从 deepseek-ai/deepseek-harness 原样复制的客户端插件 bundle
// （apps/web/tests/fixtures/plugins/fixture-layout-bottom/client.js）。
//
// 它是**真实产物形态**：window.__ModuleLoader__.load + factory(require) +
// 相对 '' 的 require('@deepseek-ai/dsh-client-ui-primitives')。我们不改一个字符，
// 用它验证 shim 能吃下真实编译器输出，而不是只吃自己手搓的元素。
window.__ModuleLoader__.load({
  id: '@fixture/layout-bottom',
  factory(require) {
    const React = require('react')
    const { Button } = require('@deepseek-ai/dsh-client-ui-primitives')
    const h = React.createElement
    function Bottom({ t }) {
      const [height, setHeight] = React.useState(240)
      if (height === 0) return null
      return h('section', {
        'aria-label': t('title'), 'data-bottom-fixture': '',
        style: { height, boxSizing: 'border-box', padding: 16 },
      },
      h('input', { 'aria-label': t('input') }),
      h(Button, { onClick: () => setHeight(360) }, t('grow')),
      h(Button, { onClick: () => setHeight(0) }, t('collapse')))
    }
    return {
      inject: ['slots', 'locale'],
      apply(ctx) {
        const labels = { title: 'Bottom content', input: 'Bottom input', grow: 'Grow bottom', collapse: 'Collapse bottom' }
        ctx.effect(() => ctx.locale.register('fixtureBottom', { en: labels, zh: labels }))
        ctx.slots.inject('shell.bottom', () => ctx.slots.register({
          name: 'shell.bottom', locale: 'fixtureBottom',
        }, Bottom))
      },
    }
  },
})
