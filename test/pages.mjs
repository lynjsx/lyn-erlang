// Opens every view of Studio and the Admin Console, as this port serves the pages and with what it really answers:
// no view shows an error, none has a token that nothing filled in, and each shows something of the app.
//
//   node test/pages.mjs <answers.json>    # {studio: {html, answers, says}}, {admin: …} or both
//
// test/lyn_contract_tests.erl writes the file and runs this. test/dom.js is lyn-php's (tests/js/dom.js), unchanged.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import dom from './dom.js';

const { studio, admin } = JSON.parse(fs.readFileSync(process.argv[2], 'utf8'));

async function start({ html, answers }, prefix) {
  const page = dom.open(html, {
    fetch: async url => {
      assert.ok(url.startsWith(prefix), url);
      const action = decodeURIComponent(url.slice(prefix.length)).replace('&refresh=0', '');
      if (action in answers) return { body: answers[action] };
      // Asked in another way (another repository, table or user): the same kind of answer
      const near = Object.keys(answers).find(k => k.split('?')[0] === action.split('?')[0]);
      return near ? { body: answers[near] } : { status: 404, body: { ok: false, error: 'Nothing answers ' + action } };
    },
  });
  await page.idle();
  return page;
}

async function open(page, main, [tab, sub], says) {
  page.run(`switchTab(${JSON.stringify(tab)}, ${JSON.stringify(sub ?? null)})`);
  await page.idle();
  const name = sub ? `${tab}/${sub}` : tab, text = page.text(main);
  assert.ok(text.length > 20, `${name} is empty: ${text}`);
  assert.ok(!page.find(`${main} [role="alert"]`) || tab === 'graph', `${name} shows an error: ${text.slice(0, 300)}`);
  // (`undefined` is a value in Erlang: the docs may say it)
  const odd = text.match(tab === 'docs' ? /.{0,80}(\{\{|\[object Object\]).{0,40}/ : /.{0,80}(\{\{|undefined|\[object Object\]|NaN).{0,40}/);
  assert.ok(!odd, `${name}: ${odd?.[0]}`);
  // Text from the database and the code is text here, never markup
  assert.ok(!page.find('[onerror]'), `${name} took a text for markup`);
  if (says) assert.ok(text.includes(says), `${name} shows "${says}": ${text.slice(0, 600)}`);
}

// Studio
let views = 0, page;
if (studio) {
  page = await start(studio, '/_lyn/studio/api/');
  for (const view of [
    ['overview', 'summary'], ['overview', 'env'], ['overview', 'cache'],
    ['routes', 'pages'], ['routes', 'endpoints'], ['routes', 'rpc'], ['routes', 'services'], ['routes', 'playground'], ['graph'],
    ['auth', 'impersonation'], ['auth', 'matrix'], ['auth', 'global'], ['auth', 'builtin'],
    ['db', 'tables'], ['db', 'table:notes'], ['db', 'sql'], ['db', 'migrations'], ['db', 'queue'],
    ['activity', 'live'], ['activity', 'schedules'], ['activity', 'mail'],
    ['ui', 'catalog'], ['ui', 'remote'], ['ui', 'crud'], ['ui', 'export'], ['ui', 'install'], ['profiler', 'all'], ['diagnostics'],
  ]) {
    await open(page, '#studio-main', view, view[0] === 'graph' ? null : studio.says[view.filter(Boolean).join('/')]);
    views++;
}
// Each component of the graph is in its list, with its place in the code
page.run(`switchTab("graph", null)`);
await page.idle();
for (const c of studio.answers.graph.components) {
  page.all('.lg-item').find(b => b.dataset.id === c.id).click();
  assert.ok(page.text('.lg-info').includes(`${c.file}:${c.line}`), c.name);
  page.all('.lg-item').find(b => b.dataset.id === c.id).click();
}
page.close();
}

// The Admin Console
if (admin) {
  page = await start(admin, '/_lyn/admin/api/');
  for (const view of [
    ['overview'], ...admin.answers.schema.groups.map(g => [g.slug]),
    ['rbac', 'roles'], ['rbac', 'groups'], ['rbac', 'permissions'], ['rbac', 'inspect'],
    ...admin.answers.docs.sections.map(s => ['docs', s.id]),
  ]) {
    await open(page, '#admin-main', view, admin.says[view.join('/')]);
    views++;
}
page.close();
}
console.log(`${views} views opened, no errors`);
