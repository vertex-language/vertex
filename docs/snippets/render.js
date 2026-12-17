// Renders each snippet here (`*.vs`) to a PNG card for the READMEs, as
// VS Code shows it: the vscode-vertex grammar, the Light+ theme and
// JetBrains Mono, on a white card with a light border. Plain identifiers,
// which the grammar leaves unscoped, take Light+'s variable color, as
// semantic highlighting shows them.
//
//   node docs/snippets/render.js [OUT_DIR] [NAME...]
//
// OUT_DIR defaults to docs/assets/snippets. Run `docs/snippets/check.sh`
// first: every snippet is a real program that compiles and runs.
//
// Needs, from the environment or these defaults:
//   VSCODE_VERTEX  a vscode-vertex checkout with `npm ci` run (../vscode-vertex)
//   VSCODE_THEMES  VS Code's theme-defaults/themes folder (macOS app bundle)
//   CHROME         a headless Chrome (puppeteer's chrome-headless-shell cache)
//   FONT           JetBrainsMono-Regular.ttf (Android Studio's bundled copy)
const fs = require('fs');
const os = require('os');
const path = require('path');
const { execFileSync } = require('child_process');

const HERE = __dirname;
const ROOT = path.join(HERE, '..', '..');
const VSCODE_VERTEX = process.env.VSCODE_VERTEX || path.join(ROOT, '..', 'vscode-vertex');
const VSCODE_THEMES = process.env.VSCODE_THEMES ||
  '/Applications/Visual Studio Code.app/Contents/Resources/app/extensions/theme-defaults/themes';
const FONT = process.env.FONT ||
  '/Applications/Android Studio.app/Contents/jbr/Contents/Home/lib/fonts/JetBrainsMono-Regular.ttf';
const CHROME = process.env.CHROME || findChrome();

// The card: 1000px wide at 2x, 17px text on 26px lines.
const WIDTH = 1000;
const LINE = 26;
const PAD_Y = 34;
const PAD_X = 38;
const BORDER = 1;

function findChrome() {
  const base = path.join(os.homedir(), '.cache', 'puppeteer', 'chrome-headless-shell');
  for (const v of fs.existsSync(base) ? fs.readdirSync(base).sort().reverse() : []) {
    for (const d of fs.readdirSync(path.join(base, v))) {
      const exe = path.join(base, v, d, 'chrome-headless-shell');
      if (fs.existsSync(exe)) return exe;
    }
  }
  throw new Error('set CHROME to a headless Chrome');
}

const req = (m) => require(require.resolve(m, { paths: [VSCODE_VERTEX] }));
const vsctm = req('vscode-textmate');
const oniguruma = req('vscode-oniguruma');

// Light+ is Light (VS) plus its own rules, on black text.
function loadTheme(file) {
  const t = JSON.parse(fs.readFileSync(path.join(VSCODE_THEMES, file), 'utf8'));
  const base = t.include ? loadTheme(t.include) : [];
  return base.concat(t.tokenColors || []);
}

async function grammar() {
  const wasm = fs.readFileSync(require.resolve('vscode-oniguruma/release/onig.wasm', { paths: [VSCODE_VERTEX] })).buffer;
  await oniguruma.loadWASM(wasm);
  const registry = new vsctm.Registry({
    onigLib: Promise.resolve({
      createOnigScanner: (p) => new oniguruma.OnigScanner(p),
      createOnigString: (s) => new oniguruma.OnigString(s),
    }),
    loadGrammar: async (scope) => {
      const file = scope === 'source.vtx' ? 'vertex.tmLanguage.json'
        : scope === 'source.vsmod' ? 'vsmod.tmLanguage.json'
        : null;
      if (!file) return null;
      const p = path.join(VSCODE_VERTEX, 'syntaxes', file);
      return vsctm.parseRawGrammar(fs.readFileSync(p, 'utf8'), p);
    },
  });
  registry.setTheme({
    name: 'Light+',
    settings: [{ settings: { foreground: '#000000', background: '#FFFFFF' } }, ...loadTheme('light_plus.json')],
  });
  return {
    vtx: await registry.loadGrammar('source.vtx'),
    vsmod: await registry.loadGrammar('source.vsmod'),
    colors: registry.getColorMap(),
  };
}

const esc = (s) => s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
const VARIABLE = '#001080'; // Light+'s `variable`

// A run of default-colored text: its identifiers in the variable color.
function plain(text) {
  return text.split(/(\b[a-z_][A-Za-z0-9_]*\b)/).map((part, i) =>
    part === '' ? '' : `<span style="color:${i % 2 ? VARIABLE : '#000000'}">${esc(part)}</span>`).join('');
}

function highlight(g, colors, text) {
  let rule = vsctm.INITIAL;
  return text.split('\n').map((line) => {
    const r = g.tokenizeLine2(line, rule);
    rule = r.ruleStack;
    let html = '';
    for (let i = 0; i < r.tokens.length; i += 2) {
      const start = r.tokens[i];
      const end = i + 2 < r.tokens.length ? r.tokens[i + 2] : line.length;
      const meta = r.tokens[i + 1];
      const fg = colors[(meta & 0x00ff8000) >>> 15];
      const style = (meta & 0x00007800) >>> 11;
      if (fg.toUpperCase() === '#000000' && style === 0) {
        html += plain(line.slice(start, end));
        continue;
      }
      let css = `color:${fg}`;
      if (style & 1) css += ';font-style:italic';
      if (style & 2) css += ';font-weight:bold';
      html += `<span style="${css}">${esc(line.slice(start, end))}</span>`;
    }
    return html || ' ';
  }).join('\n');
}

function page(body) {
  return `<!DOCTYPE html><html><head><meta charset="utf-8"><style>
@font-face { font-family: "JetBrains Mono"; src: url("${new URL('file://' + FONT).href}"); }
html, body { margin: 0; background: transparent; }
.card {
  box-sizing: border-box; width: ${WIDTH}px;
  padding: ${PAD_Y}px ${PAD_X}px; border: ${BORDER}px solid #E5E5E5; border-radius: 17px;
  background: #FFFFFF;
}
pre {
  margin: 0; font: 17px/${LINE}px "JetBrains Mono", monospace;
  font-variant-ligatures: none; tab-size: 4; color: #000000;
}
</style></head><body><div class="card"><pre>${body}</pre></div></body></html>`;
}

(async () => {
  const [outArg, ...names] = process.argv.slice(2);
  const out = path.resolve(outArg || path.join(ROOT, 'docs', 'assets', 'snippets'));
  fs.mkdirSync(out, { recursive: true });
  const hl = await grammar();
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'snippets-'));
  const files = fs.readdirSync(HERE).filter((f) => f.endsWith('.vs') || f.endsWith('.vsmod')).sort()
    .filter((f) => names.length === 0 || names.includes(f.replace(/\.(vs|vsmod)$/, '')));
  for (const f of files) {
    const ext = path.extname(f);
    const stem = path.basename(f, ext);
    const g = ext === '.vsmod' ? hl.vsmod : hl.vtx;
    const text = fs.readFileSync(path.join(HERE, f), 'utf8').replace(/\n+$/, '');
    const lines = text.split('\n').length;
    const height = lines * LINE + 2 * (PAD_Y + BORDER);
    const html = path.join(tmp, f + '.html');
    fs.writeFileSync(html, page(highlight(g, hl.colors, text)));
    const png = path.join(out, stem + '.png');
    execFileSync(CHROME, [
      '--headless', '--disable-gpu', '--hide-scrollbars', '--force-device-scale-factor=2',
      '--default-background-color=00000000', `--window-size=${WIDTH},${height}`,
      `--screenshot=${png}`, 'file://' + html,
    ], { stdio: 'ignore' });
    console.log(`${path.relative(process.cwd(), png)} (${lines} lines)`);
  }
  fs.rmSync(tmp, { recursive: true, force: true });
})();
