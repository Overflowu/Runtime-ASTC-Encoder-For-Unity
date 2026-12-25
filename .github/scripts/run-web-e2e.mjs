#!/usr/bin/env node
/**
 * Headless Chromium / Edge Playwright E2E runner for Unity WebGL 2.0 and Unity 6 WebGPU player builds.
 *
 * Usage:
 *   node .github/scripts/run-web-e2e.mjs --build-dir build/WebGL/ASTCEncoder --api webgl2
 *   node .github/scripts/run-web-e2e.mjs --build-dir build/WebGPU/ASTCEncoder --api webgpu
 *
 * Options:
 *   --build-dir <dir>         Directory containing Unity's generated index.html & Build/ folder (required)
 *   --api <webgl2|webgpu>     Graphics backend expectations & browser launch flags (default: webgl2)
 *   --timeout <ms>            Maximum wait time for [ASTC_E2E] ASTC_E2E_PASSED (default: 180000)
 *   --channel <name>          Optional Playwright browser channel (e.g. chrome, msedge)
 *   --executable-path <path>  Optional explicit Chromium/Chrome/Edge executable path
 *   --headed                  Launch non-headless window (useful for local GPU debugging)
 */

import http from 'node:http';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawn } from 'node:child_process';
import { existsSync } from 'node:fs';

function parseArgs(argv) {
  const opts = {
    buildDir: '',
    api: 'webgl2',
    timeoutMs: 180000,
    channel: '',
    executablePath: '',
    headed: false,
  };

  for (let i = 2; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === '--build-dir' && i + 1 < argv.length) {
      opts.buildDir = argv[++i];
    } else if (arg === '--api' && i + 1 < argv.length) {
      opts.api = argv[++i].toLowerCase();
    } else if (arg === '--timeout' && i + 1 < argv.length) {
      opts.timeoutMs = Number(argv[++i]);
    } else if (arg === '--channel' && i + 1 < argv.length) {
      opts.channel = argv[++i];
    } else if (arg === '--executable-path' && i + 1 < argv.length) {
      opts.executablePath = argv[++i];
    } else if (arg === '--headed') {
      opts.headed = true;
    } else if (arg === '--help' || arg === '-h') {
      console.log('Usage: node .github/scripts/run-web-e2e.mjs --build-dir <dir> [--api webgl2|webgpu] [--timeout 180000]');
      process.exit(0);
    } else {
      throw new Error(`Unknown or incomplete argument: ${arg}`);
    }
  }

  if (!opts.buildDir) {
    throw new Error('--build-dir <dir> is required.');
  }
  if (opts.api !== 'webgl2' && opts.api !== 'webgpu') {
    throw new Error(`Unsupported --api '${opts.api}'. Expected 'webgl2' or 'webgpu'.`);
  }
  return opts;
}

function resolveMimeType(filePath) {
  let clean = filePath;
  if (clean.endsWith('.gz')) clean = clean.slice(0, -3);
  else if (clean.endsWith('.br')) clean = clean.slice(0, -3);
  else if (clean.endsWith('.unityweb')) {
    if (clean.includes('.wasm')) return 'application/wasm';
    if (clean.includes('.js')) return 'application/javascript';
    return 'application/octet-stream';
  }

  const ext = path.extname(clean).toLowerCase();
  switch (ext) {
    case '.html': return 'text/html; charset=utf-8';
    case '.js':
    case '.mjs': return 'application/javascript; charset=utf-8';
    case '.wasm': return 'application/wasm';
    case '.json': return 'application/json; charset=utf-8';
    case '.css': return 'text/css; charset=utf-8';
    case '.png': return 'image/png';
    case '.jpg':
    case '.jpeg': return 'image/jpeg';
    case '.svg': return 'image/svg+xml';
    case '.ico': return 'image/x-icon';
    case '.data':
    case '.symbols':
    default: return 'application/octet-stream';
  }
}

function startStaticServer(rootDir, onBrowserLog = null) {
  const resolvedRoot = path.resolve(rootDir);
  const indexHtml = path.join(resolvedRoot, 'index.html');
  if (!existsSync(indexHtml)) {
    throw new Error(`Unity Web build index.html not found in '${resolvedRoot}'.`);
  }

  const injectedBridge = `<script>
(function() {
  function post(type, text) {
    try {
      fetch('/__astc_e2e_log', {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify({ type: type, text: String(text) }),
        keepalive: true
      }).catch(function() {});
    } catch (_) {}
  }
  ['log', 'info', 'warn', 'error'].forEach(function(level) {
    var orig = console[level];
    console[level] = function() {
      var msg = Array.prototype.map.call(arguments, function(a) {
        return typeof a === 'string' ? a : (a && a.stack ? a.stack : String(a));
      }).join(' ');
      post(level, msg);
      if (orig) return orig.apply(console, arguments);
    };
  });
  window.addEventListener('error', function(e) {
    post('pageerror', (e && e.error && e.error.stack) || (e && e.message) || String(e));
  });
  window.addEventListener('unhandledrejection', function(e) {
    var r = e && e.reason;
    post('pageerror', (r && r.stack) || String(r));
  });
})();
</script>`;

  const server = http.createServer((req, res) => {
    try {
      if (req.method === 'POST' && req.url === '/__astc_e2e_log') {
        let body = '';
        req.on('data', (chunk) => { body += chunk; });
        req.on('end', () => {
          res.writeHead(200);
          res.end('ok');
          if (onBrowserLog) {
            try { onBrowserLog(JSON.parse(body)); } catch {}
          }
        });
        return;
      }

      const reqUrl = new URL(req.url || '/', 'http://127.0.0.1');
      let relPath = decodeURIComponent(reqUrl.pathname);
      if (relPath === '/' || relPath === '') {
        relPath = '/index.html';
      }

      const fullPath = path.resolve(resolvedRoot, '.' + relPath);
      if (!fullPath.startsWith(resolvedRoot)) {
        res.writeHead(403);
        res.end('Forbidden');
        return;
      }

      if (!existsSync(fullPath) || fs.statSync(fullPath).isDirectory()) {
        res.writeHead(404);
        res.end('Not Found');
        return;
      }

      const headers = {
        'Content-Type': resolveMimeType(fullPath),
        'Cross-Origin-Opener-Policy': 'same-origin',
        'Cross-Origin-Embedder-Policy': 'require-corp',
        'Cache-Control': 'no-store',
      };

      if (onBrowserLog && relPath === '/index.html' && !fullPath.endsWith('.gz') && !fullPath.endsWith('.br')) {
        let html = fs.readFileSync(fullPath, 'utf-8');
        if (html.includes('<head>')) {
          html = html.replace('<head>', '<head>' + injectedBridge);
        } else {
          html = injectedBridge + html;
        }
        res.writeHead(200, headers);
        res.end(html);
        return;
      }

      if (fullPath.endsWith('.gz')) {
        headers['Content-Encoding'] = 'gzip';
      } else if (fullPath.endsWith('.br')) {
        headers['Content-Encoding'] = 'br';
      }

      res.writeHead(200, headers);
      fs.createReadStream(fullPath).pipe(res);
    } catch (err) {
      res.writeHead(500);
      res.end(String(err));
    }
  });

  return new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(0, '127.0.0.1', () => {
      const addr = server.address();
      resolve({ server, port: addr.port });
    });
  });
}

function findSystemChromiumFallback() {
  const candidates = process.platform === 'win32'
    ? [
        'C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe',
        'C:\\Program Files (x86)\\Google\\Chrome\\Application\\chrome.exe',
        'C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe',
        'C:\\Program Files\\Microsoft\\Edge\\Application\\msedge.exe',
      ]
    : process.platform === 'darwin'
    ? [
        '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
        '/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge',
      ]
    : [
        '/usr/bin/google-chrome',
        '/usr/bin/google-chrome-stable',
        '/usr/bin/chromium',
        '/usr/bin/chromium-browser',
        '/usr/bin/microsoft-edge',
      ];

  for (const candidate of candidates) {
    if (existsSync(candidate)) {
      return candidate;
    }
  }
  return '';
}

async function tryImportPlaywright() {
  try {
    return await import('playwright');
  } catch {
    try {
      return await import('playwright-core');
    } catch {
      return null;
    }
  }
}

function buildChromiumFlags(opts) {
  const args = [
    '--no-sandbox',
    '--disable-dev-shm-usage',
    '--ignore-gpu-blocklist',
    '--enable-webgl',
    '--no-first-run',
    '--no-default-browser-check',
  ];

  if (opts.api === 'webgpu') {
    args.push(
      '--enable-unsafe-webgpu',
      '--enable-features=Vulkan,UseSkiaRenderer'
    );
  } else {
    args.push('--use-angle=swiftshader');
  }
  return args;
}

async function launchBrowser(chromium, opts) {
  const args = buildChromiumFlags(opts);

  const baseLaunch = {
    headless: !opts.headed,
    args,
  };

  if (opts.executablePath) {
    return await chromium.launch({ ...baseLaunch, executablePath: opts.executablePath });
  }
  if (opts.channel) {
    return await chromium.launch({ ...baseLaunch, channel: opts.channel });
  }

  try {
    return await chromium.launch(baseLaunch);
  } catch (err) {
    const fallbackExe = findSystemChromiumFallback();
    if (!fallbackExe) {
      throw err;
    }
    console.log(`[run-web-e2e] Bundled Playwright Chromium unavailable; falling back to system browser: ${fallbackExe}`);
    return await chromium.launch({ ...baseLaunch, executablePath: fallbackExe });
  }
}

async function runWithDirectChromium(opts, browserExe) {
  let verdictResolve;
  let verdictReject;
  const verdictPromise = new Promise((resolve, reject) => {
    verdictResolve = resolve;
    verdictReject = reject;
  });

  const timer = setTimeout(() => {
    verdictReject(new Error(`Timed out after ${opts.timeoutMs} ms waiting for [ASTC_E2E] ASTC_E2E_PASSED.`));
  }, opts.timeoutMs);

  const onBrowserLog = ({ type, text }) => {
    if (type === 'pageerror') {
      console.error(`[browser:pageerror] ${text}`);
      clearTimeout(timer);
      verdictReject(new Error(text));
      return;
    }
    console.log(`[browser:${type}] ${text}`);
    if (text.includes('ASTC_E2E_FAILED')) {
      clearTimeout(timer);
      verdictReject(new Error(`Detected ASTC_E2E_FAILED in browser console: ${text}`));
    } else if (text.includes('ASTC_E2E_PASSED')) {
      clearTimeout(timer);
      verdictResolve(text);
    }
  };

  const { server, port } = await startStaticServer(opts.buildDir, onBrowserLog);
  const targetUrl = `http://127.0.0.1:${port}/index.html?astc_e2e=1`;
  const userDataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'astc-web-e2e-profile-'));

  console.log(`[run-web-e2e] Serving '${path.resolve(opts.buildDir)}' at ${targetUrl} (api=${opts.api}, direct browser=${browserExe})`);

  const launchArgs = [
    ...(opts.headed ? [] : ['--headless=new']),
    ...buildChromiumFlags(opts),
    `--user-data-dir=${userDataDir}`,
    targetUrl,
  ];

  const proc = spawn(browserExe, launchArgs, { stdio: 'ignore' });
  try {
    await verdictPromise;
    console.log(`[run-web-e2e] SUCCESS: ${opts.api.toUpperCase()} E2E smoke test passed.`);
  } finally {
    clearTimeout(timer);
    try { proc.kill(); } catch {}
    await new Promise((resolve) => server.close(() => resolve()));
    setTimeout(() => {
      try { fs.rmSync(userDataDir, { recursive: true, force: true }); } catch {}
    }, 500);
  }
}

async function main() {
  const opts = parseArgs(process.argv);
  const pw = await tryImportPlaywright();
  if (!pw) {
    const fallbackExe = opts.executablePath || findSystemChromiumFallback();
    if (!fallbackExe) {
      throw new Error("Neither 'playwright' npm package nor a local Chrome/Edge/Chromium executable was found.");
    }
    await runWithDirectChromium(opts, fallbackExe);
    return;
  }

  const { chromium } = pw;
  const { server, port } = await startStaticServer(opts.buildDir);
  const targetUrl = `http://127.0.0.1:${port}/index.html?astc_e2e=1`;

  console.log(`[run-web-e2e] Serving '${path.resolve(opts.buildDir)}' at ${targetUrl} (api=${opts.api})`);

  let browser;
  try {
    browser = await launchBrowser(chromium, opts);
    const context = await browser.newContext();
    const page = await context.newPage();

    let verdictResolve;
    let verdictReject;
    const verdictPromise = new Promise((resolve, reject) => {
      verdictResolve = resolve;
      verdictReject = reject;
    });

    const timer = setTimeout(() => {
      verdictReject(new Error(`Timed out after ${opts.timeoutMs} ms waiting for [ASTC_E2E] ASTC_E2E_PASSED.`));
    }, opts.timeoutMs);

    page.on('console', (msg) => {
      const text = msg.text();
      console.log(`[browser:${msg.type()}] ${text}`);
      if (text.includes('ASTC_E2E_FAILED')) {
        clearTimeout(timer);
        verdictReject(new Error(`Detected ASTC_E2E_FAILED in browser console: ${text}`));
      } else if (text.includes('ASTC_E2E_PASSED')) {
        clearTimeout(timer);
        verdictResolve(text);
      }
    });

    page.on('pageerror', (err) => {
      console.error(`[browser:pageerror] ${err.stack || err.message || err}`);
      clearTimeout(timer);
      verdictReject(err);
    });

    await page.goto(targetUrl, { waitUntil: 'domcontentloaded', timeout: Math.min(60000, opts.timeoutMs) });

    if (opts.api === 'webgpu') {
      const hasWebGpu = await page.evaluate(async () => {
        if (!('gpu' in navigator) || !navigator.gpu) return false;
        const adapter = await navigator.gpu.requestAdapter();
        return !!adapter;
      });
      if (!hasWebGpu) {
        clearTimeout(timer);
        throw new Error('WebGPU adapter is not available in this headless browser environment.');
      }
    }

    await verdictPromise;
    console.log(`[run-web-e2e] SUCCESS: ${opts.api.toUpperCase()} E2E smoke test passed.`);
  } finally {
    if (browser) {
      await browser.close().catch(() => {});
    }
    await new Promise((resolve) => server.close(() => resolve()));
  }
}

main().catch((err) => {
  console.error(`[run-web-e2e] FAILED: ${err.stack || err.message || err}`);
  process.exit(1);
});
