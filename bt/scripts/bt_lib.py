"""Helpers for the bt (browser test) skill.

Run     - one test run: marker, screenshots, steps, seeded-data manifest, cleanup script, HTML report.
creds() - reads BT_LOGIN="sid:password" from the environment (never from files).
new_secret() - random password or PIN for a test user this run creates.
capture_token / open_with_token - SSO redirect token replay for local origins.
"""
import base64, datetime, html, json, os, pathlib, re, secrets, stat, subprocess

LEGACY_ROOT = pathlib.Path.home() / '.claude' / 'bt'


def runs_dir(project):
    """Where new runs go: BT_HOME/<project> if set, else .dev/bt in the repo of the current directory.

    Falls back to ~/.claude/bt/<project> outside a repo, or if the repo does not git-ignore .dev,
    because reports hold on-screen names and data that must not get committed.
    """
    if os.environ.get('BT_HOME'):
        return pathlib.Path(os.environ['BT_HOME']).resolve() / project

    def git(*args, cwd=None):
        return subprocess.run(['git', *args], cwd=cwd, capture_output=True, text=True)

    # The main checkout, not the worktree: runs must outlive a deleted worktree.
    common = git('rev-parse', '--path-format=absolute', '--git-common-dir')
    if common.returncode == 0:
        repo = pathlib.Path(common.stdout.strip()).parent
        if git('check-ignore', '-q', '.dev/bt/x', cwd=repo).returncode == 0:
            return repo / '.dev' / 'bt'
        print(f'.dev is not git-ignored in {repo}; saving the run under {LEGACY_ROOT} instead')
    return LEGACY_ROOT / project


def find_run(project, run_id):
    """Directory of an existing run, in the current location or the old ~/.claude/bt one."""
    for base in (runs_dir(project), LEGACY_ROOT / project):
        if (base / run_id / 'manifest.json').exists():
            return base / run_id
    raise SystemExit(f'No run {run_id} for {project}; run this from inside the project')


def creds():
    raw = os.environ.get('BT_LOGIN', '')
    sid, _, pw = raw.partition(':')
    if not sid or not pw:
        raise SystemExit('Set BT_LOGIN="sid:password" in the environment')
    return sid, pw


def new_secret(digits=None):
    """Random password, or a numeric PIN of `digits` digits. Keep it in memory: never print or save it."""
    if digits:
        return ''.join(secrets.choice('0123456789') for _ in range(digits))
    return secrets.token_urlsafe(18)


def capture_token(browser, start_url, sso_host=None, sid_sel='input[name=sid]',
                  pw_sel='input[name=password]', submit='button[type=submit], button:has-text("登陆"), button:has-text("Log in")',
                  token_re=r'token=([^&]+)', timeout=20000):
    """Open start_url, log in on the SSO page, return the token from the redirect URL."""
    sid, pw = creds()
    ctx = browser.new_context(ignore_https_errors=True)
    page = ctx.new_page()
    page.goto(start_url, wait_until='networkidle')
    page.fill(sid_sel, sid)
    page.fill(pw_sel, pw)
    page.click(submit)
    page.wait_for_url(re.compile(token_re), timeout=timeout)
    token = re.search(token_re, page.url).group(1)
    ctx.close()
    return token


def open_with_token(browser, token, login_url, path, viewport=(1280, 900), settle_ms=1500):
    """Replay the token on the local origin's login route, then go to path. Returns (context, page)."""
    ctx = browser.new_context(ignore_https_errors=True, viewport={'width': viewport[0], 'height': viewport[1]})
    page = ctx.new_page()
    page.goto(f'{login_url}?token={token}', wait_until='networkidle')
    page.wait_for_timeout(settle_ms)
    origin = re.match(r'https?://[^/]+', login_url).group(0)
    page.goto(origin + path, wait_until='networkidle')
    page.wait_for_timeout(settle_ms)
    return ctx, page


class Run:
    def __init__(self, project, title):
        self.project, self.title = project, title
        self.id = 'bt-' + datetime.datetime.now().strftime('%Y%m%d-%H%M%S')
        self.marker = f'[{self.id}]'  # put this in a visible text field of every seeded row
        self.dir = runs_dir(project) / self.id
        (self.dir / 'shots').mkdir(parents=True, exist_ok=True)
        self.steps, self.seeded, self.notes, self.status = [], [], [], 'left-in-place'
        self.cleanup_cmd = None

    @classmethod
    def resume(cls, project, run_id):
        """Reopen a run created by an earlier process (seed in one script, drive the browser in another)."""
        run_dir = find_run(project, run_id)
        data = json.loads((run_dir / 'manifest.json').read_text())
        run = cls.__new__(cls)
        run.project, run.title, run.id, run.marker = project, data['title'], run_id, data['marker']
        run.dir = run_dir
        run.steps, run.seeded, run.notes = data['steps'], data['seeded'], data['notes']
        run.status, run.cleanup_cmd = data['status'], data['cleanup']
        return run

    def seed(self, kind, id, note=''):
        self.seeded.append({'kind': kind, 'id': str(id), 'note': note})
        self.save()

    def cleanup_script(self, body, interpreter='#!/bin/sh'):
        """Write cleanup.sh (exact-id deletes only). Do this at seed time."""
        path = self.dir / 'cleanup.sh'
        path.write_text(f'{interpreter}\nset -e\n{body}\n')
        path.chmod(path.stat().st_mode | stat.S_IEXEC)
        self.cleanup_cmd = str(path)
        self.save()

    def shot(self, page, name, caption='', **kw):
        fname = f'{len(list((self.dir / "shots").glob("*.png"))) + 1:02d}-{re.sub(r"[^A-Za-z0-9_-]+", "-", name)}.png'
        page.screenshot(path=str(self.dir / 'shots' / fname), **kw)
        return {'file': fname, 'caption': caption}

    def step(self, name, ok, detail='', shot=None):
        self.steps.append({'name': name, 'ok': bool(ok), 'detail': detail, 'shot': shot})
        print(('PASS' if ok else 'FAIL'), name, detail)
        return ok

    def note(self, text):
        self.notes.append(text)

    def save(self):
        (self.dir / 'manifest.json').write_text(json.dumps({
            'run_id': self.id, 'marker': self.marker, 'title': self.title, 'status': self.status,
            'cleanup': self.cleanup_cmd, 'seeded': self.seeded, 'steps': self.steps, 'notes': self.notes,
        }, ensure_ascii=False, indent=2))

    def render_report(self, extra=()):
        """Write a self-contained report.html (theme-aware, screenshots embedded) and return its path."""
        e = html.escape
        def img(s):
            data = base64.b64encode((self.dir / 'shots' / s['file']).read_bytes()).decode()
            return f'<figure><img src="data:image/png;base64,{data}" alt="{e(s["caption"] or s["file"])}"><figcaption>{e(s["caption"])}</figcaption></figure>'
        runs = [self, *extra]
        total = sum(len(r.steps) for r in runs)
        passed = sum(s['ok'] for r in runs for s in r.steps)
        def steps_html(r):
            return ''.join(
                f'<li class="{"ok" if s["ok"] else "bad"}"><div class="head"><span class="tag">{"通过" if s["ok"] else "失败"}</span><b>{e(s["name"])}</b></div>'
                f'{"<p>" + e(s["detail"]) + "</p>" if s["detail"] else ""}{img_of(r, s["shot"]) if s["shot"] else ""}</li>' for s in r.steps)
        def img_of(r, s):
            data = base64.b64encode((r.dir / 'shots' / s['file']).read_bytes()).decode()
            return f'<figure><img src="data:image/png;base64,{data}" alt="{e(s["caption"] or s["file"])}"><figcaption>{e(s["caption"])}</figcaption></figure>'
        def seeded_html(r):
            rows_ = ''.join(f'<tr><td>{e(x["kind"])}</td><td><code>{e(x["id"])}</code></td><td>{e(x["note"])}</td></tr>' for x in r.seeded) \
                or '<tr><td colspan="3">本次没有写入测试数据</td></tr>'
            return (f'<h3>{e(r.title)} <code>{e(r.id)}</code></h3>'
                    f'<p>标记 <code>{e(r.marker)}</code>，清单与脚本在 <code>{e(str(r.dir))}</code>。</p>'
                    f'<div class="scroll"><table><thead><tr><th>类型</th><th>ID</th><th>备注</th></tr></thead><tbody>{rows_}</tbody></table></div>'
                    f'<p>删除：<code>{e(r.cleanup_cmd or "（无）")}</code>（或 <code>/bt clean {e(r.id)}</code>）</p>')
        if extra:
            rows = ''.join(f'<h3>{e(r.title)}</h3><ol>{steps_html(r)}</ol>' for r in runs)
        else:
            rows = f'<ol>{steps_html(self)}</ol>'
        seeded_all = ''.join(seeded_html(r) for r in runs)
        notes = ''.join(f'<li>{e(n)}</li>' for r in runs for n in r.notes)
        page = f'''<title>{e(self.title)} 浏览器测试</title>
<meta name="claude:viewport-fit-sides" content="cover">
<style>
:root{{--bg:#f6f7f9;--surface:#fff;--fg:#1b2430;--muted:#5d6877;--line:#dde2ea;--ok:#17794a;--bad:#b3261e;--chip:#e8eef8}}
@media (prefers-color-scheme: dark){{:root:not([data-theme="light"]){{--bg:#12171e;--surface:#1a212b;--fg:#e6ebf2;--muted:#98a3b3;--line:#2c3644;--ok:#4cc38a;--bad:#f07a72;--chip:#223148;color-scheme:dark}}}}
:root[data-theme="dark"]{{--bg:#12171e;--surface:#1a212b;--fg:#e6ebf2;--muted:#98a3b3;--line:#2c3644;--ok:#4cc38a;--bad:#f07a72;--chip:#223148;color-scheme:dark}}
body{{background:var(--bg);color:var(--fg);font-family:"Noto Sans SC","PingFang SC",system-ui,sans-serif;line-height:1.6;padding-block:28px 56px;padding-left:max(16px,env(safe-area-inset-left,0px));padding-right:max(16px,env(safe-area-inset-right,0px))}}
main{{max-width:900px;margin:0 auto;display:flex;flex-direction:column;gap:32px}}
h1{{font-size:26px;margin:0 0 6px;text-wrap:balance}} h2{{font-size:18px;margin:0 0 10px}} h3{{font-size:15px;margin:18px 0 8px}} p{{margin:0 0 8px;color:var(--muted)}}
code{{font-family:ui-monospace,Menlo,Consolas,monospace;font-size:.88em;background:var(--chip);padding:1px 5px;border-radius:4px;word-break:break-all}}
ol{{list-style:none;margin:0;padding:0;display:flex;flex-direction:column;gap:14px}}
li{{background:var(--surface);border:1px solid var(--line);border-radius:8px;padding:12px 14px;min-width:0}}
.head{{display:flex;gap:10px;align-items:baseline;flex-wrap:wrap}} .tag{{font-size:12px;font-weight:700}}
li.ok .tag{{color:var(--ok)}} li.bad .tag{{color:var(--bad)}} li.bad{{border-color:var(--bad)}}
figure{{margin:10px 0 0}} figure img{{display:block;width:100%;height:auto;border:1px solid var(--line);border-radius:4px}}
figcaption{{color:var(--muted);font-size:13px;padding-top:4px}}
.scroll{{overflow-x:auto}} table{{border-collapse:collapse;width:100%;background:var(--surface);border:1px solid var(--line);font-size:14px}}
th,td{{text-align:left;padding:8px 12px;border-bottom:1px solid var(--line);vertical-align:top}} th{{color:var(--muted);font-size:12px}}
.sum{{font-variant-numeric:tabular-nums}}
</style>
<main>
<header><h1>{e(self.title)} 浏览器测试</h1><p class="sum">{passed}/{total} 项通过 · 运行编号 {" ".join("<code>" + e(r.id) + "</code>" for r in runs)}</p></header>
<section><h2>步骤与截图</h2>{rows}</section>
<section><h2>留下的测试数据</h2><p>每条测试数据的可见字段里都带有对应运行的标记。</p>{seeded_all}</section>
{"<section><h2>说明</h2><ul>" + notes + "</ul></section>" if notes else ""}
</main>'''
        out = self.dir / 'report.html'
        out.write_text(page)
        return str(out)
