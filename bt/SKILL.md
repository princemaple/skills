---
name: bt
description: Browser test a change in the real running app with Playwright, using a login given as a parameter (`/bt [sid:password] [what to test]`) or, without one, a test user it creates itself. Seeds clearly-marked test data, drives the UI, takes screenshots, and publishes the results as an artifact. Test data is left in place by default but tagged with a run id and a ready-made cleanup script, so it is easy to find and delete (`/bt clean`). Use whenever the user says "bt", "browser test", "test it in the browser", "try it with the login", "show me it working", or wants screenshots of a feature or fix as proof, even if they don't mention Playwright.
---

# bt: browser test with Playwright

Prove a change works in the real app, the way a user would see it, and leave behind evidence the user can look at and data they can delete.

## Arguments

`/bt [<sid>:<password>] [what to test]` or `/bt clean [run-id|all]`

- The first token is the login if it has the form `sid:password`; otherwise there is no login and everything is "what to test". Treat the password as a secret: pass it to scripts only through the environment (`BT_LOGIN='sid:pw' python3 script.py`), and never write it into a file, the artifact, a commit, a PR, a memory, or a log you print. If no login is given, don't ask: create or mock a test user (see "No login given").
- No "what to test" means: derive it from the current branch's diff (`git diff main...`) and the conversation. State the scenarios you chose before running them.
- `clean` switches to cleanup mode (see the end).

## Workflow

1. **Orient.** Read the project's CLAUDE.md and memory for how to run the app (compose files, ports, build flags). Check what is already running before starting anything. Find the real login flow by opening the app with Playwright and taking a screenshot first; guessing selectors wastes time.
2. **Get the code running.** Sync changed files into the running app, run migrations, and build the frontend the way the project says (often a dev configuration, because the default may point at production SSO). Run the project's own test suite only if the user asked; this skill is about the browser.
3. **Log in.** With no login given, follow "No login given" below. Otherwise use `scripts/bt_lib.py`. Many apps use SSO that redirects to a hostname you cannot reach locally. In that case read the token from the redirect URL and replay it against the local origin (`capture_token` then `open_with_token`). Note what the account can do (admin or not, which roles) because it decides which scenarios are possible.
4. **Seed data.** Create only what the scenarios need. Every seeded record must be identifiable:
   - Put the run marker (`[bt-YYYYMMDD-HHMMSS]`, from `Run.marker`) in a human-visible text field such as a name, title or description, so a person scanning the UI can tell it is test data.
   - Record every row's exact id with `run.seed(kind, id)`.
   - Write the cleanup script **at seed time** with `run.cleanup_script(...)`, deleting by those exact ids only, never by LIKE or prefix. It must be runnable by someone who has not read this skill, so make it one command and show that command in the report.
   - Prefer the app's own code path (a context function, an API call) over raw SQL so derived data stays consistent. Do not touch pre-existing rows.
5. **Drive the UI.** Playwright sync API, `ignore_https_errors` for local certs. Screenshot at each meaningful state: before, after each action, the final state, and error states. Record each check with `run.step(name, ok, detail, shot)`. Prefer stable `data-test` selectors, and add them to the app if missing. Also exercise the negative cases the change is meant to block (forbidden actions should fail), using in-page `fetch` with the session token. Use `page.on('dialog', ...)` for native prompts. Printed layouts: `page.emulate_media(media='print')`.
6. **Report.** `run.save()` then `run.render_report()` writes a self-contained HTML page (screenshots embedded). Load the `artifact-design` skill, check the page against it, and publish it with the Artifact tool. Say plainly which steps failed or were not covered; do not round a failure up to a pass.
7. **Finish.** Tell the user: the artifact link, the pass/fail count, the run id and marker, where the manifest lives (`run.dir`), and the exact cleanup command. Remind them the artifact is private and contains whatever names and data were on screen.

## No login given

Local or dev environments only: never create or mock a user in production or in a shared SSO that real people use. Say which option you used in the report. Take the first that works:

1. **No login needed.** Some surfaces are open on localhost. Check before creating anything.
2. **Create a test user** in the app's own local database, through its own code path (context function, seed helper, sign-up form). Put the run marker in the name, record the id with `run.seed('user', id)`, and include it in the cleanup script. Give it only the roles, groups or department the scenarios need, and create a second user where a scenario needs someone who must be refused. Check that creating it sends no real invitation, email or chat message.
3. **Mock the user** when accounts live in an external or shared service: run a stub of that service, or a throwaway copy of the app pointed at one, and sign the stub's tokens with a key generated for this run. Use a made-up id, not a real person's. Never weaken or bypass auth in the project's code to do this. The report must say that the real login was not tested.
4. **Ask** only if none of these is possible, and say why.

Get the password or PIN from `new_secret()`, keep it in memory, and pass it to other processes through the environment or stdin. It follows the same rules as a given password. If a later script needs to log in again, set a new one on the test user.

## Safety, because tests touch a live-ish environment

- Dev stacks often share real external services (SSO, chat/DingTalk, email, payments). Before seeding or clicking anything that sends a message, check whether it can reach real people. If it can, disable it for the run or skip that scenario and say so.
- Log in only as the given account or a test user this run created. Never sign in as, mint a token for, or reset the password of a real user, and do not use secrets found in config to impersonate anyone. If a scenario needs another user's action, simulate it from the backend with a clearly marked seed, and say that is what you did.
- Seed data may reference real people's ids because the user directory is real. Use them only as ids in local test rows, and note it in the report.
- Do not commit or push anything as part of `/bt`.

## Where runs are stored

`.dev/bt/<run-id>/` in the project's main checkout, so run scripts from inside the project (the script itself can live elsewhere). If `.dev` is not git-ignored there, or there is no repo, the library falls back to `~/.claude/bt/<project>/` and says so. The Artifact tool may refuse to publish from there; tell the user instead of moving the file. `BT_HOME` overrides both.

## Cleanup mode: `/bt clean [run-id|all]`

List runs under `.dev/bt/` (and `~/.claude/bt/<project>/`, if the fallback was used) with their markers and seeded counts. For a named run, show what the cleanup script will delete (read it first), run it, then verify the rows are gone and mark the run `cleaned` in its manifest. For `all`, confirm once, then clean runs oldest first. Never delete anything that is not in a manifest.

## Helper library

`scripts/bt_lib.py` provides `Run` (run id, marker, screenshots, steps, manifest, cleanup script, report), `creds()`, `new_secret()`, `capture_token()` and `open_with_token()`. Import it with `sys.path.insert(0, '<skill dir>/scripts')`. Read the docstrings before use.

Typical script shape:

```python
import sys; sys.path.insert(0, '/root/.claude/skills/bt/scripts')
from bt_lib import *
from playwright.sync_api import sync_playwright

run = Run(project='songri-desk', title='Payable approval')
with sync_playwright() as p:
    b = p.chromium.launch()
    token = capture_token(b, 'https://localhost:8443/app/', sso_host='comms.example.com')
    ctx, page = open_with_token(b, token, login_url='https://localhost:8443/app/login', path='/app/list')
    run.step('list renders', page.locator('table').count() == 1, shot=run.shot(page, 'list', 'Initial list'))
    b.close()
run.save(); print(run.render_report())
```

`capture_token` assumes a username/password form (`input[name=sid]`, `input[name=password]`, a submit button) and a `token=` query param in the redirect; pass selectors and a regex when the app differs.
