const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const { join } = require('node:path');
const test = require('node:test');
const vm = require('node:vm');

test('repeated SHA-256 copies restore the label 1600 ms after the last copy', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const writes = [];
  const context = {
    URL, setTimeout, clearTimeout, window: {},
    FlClashSite: { translate: (_, key) => key },
    document: { currentScript: { src: 'https://example.org/assets/app.js' }, documentElement: { lang: 'en' } },
    matchMedia: () => ({}),
    navigator: { clipboard: { writeText: async (text) => writes.push(text) } },
  };
  const source = readFileSync(join(__dirname, '../../site/assets/app.js'), 'utf8');
  vm.runInNewContext(source.replace('  start();', '  globalThis.copyText = copyText;'), context);
  const classes = new Set(['sha']);
  const button = {
    textContent: 'SHA-256',
    dataset: {},
    classList: {
      add: (name) => classes.add(name),
      remove: (name) => classes.delete(name),
      contains: (name) => classes.has(name),
    },
  };
  await context.copyText('digest', button);
  t.mock.timers.tick(1000);
  await context.copyText('digest', button);
  t.mock.timers.tick(1599);
  assert.deepEqual(writes, ['digest', 'digest']);
  assert.equal(button.textContent, 'copied');
  assert.ok(classes.has('done'));
  t.mock.timers.tick(1);
  assert.equal(button.textContent, 'SHA-256');
  assert.ok(!classes.has('done'));
});
