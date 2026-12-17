# oer-sandbox

Deployment kit for the OER Exchange platform's "Try it" sandbox — a
same-origin static deployment of [Moodle Playground](https://github.com/ateeducacion/moodle-playground)
(in-browser Moodle via PHP-WASM). A trial runs entirely in the visitor's
browser: nothing is executed on the server, and there are no containers
to run.

This repo does **not** vendor the playground source. `scripts/install.sh`
clones Moodle Playground itself at a pinned commit and builds it; nothing
here assumes a clone already exists somewhere on disk. The scripts run on
any machine — every path and version is an environment variable with a
sane default (see `scripts/common.sh`).

## Installing on a fresh machine

```bash
git clone <this-repo> oer-sandbox
oer-sandbox/scripts/install.sh
```

That clones the playground (`PLAYGROUND_REPO` at `PLAYGROUND_REF`, into
the gitignored `playground/` inside this repo), builds the service
worker, shell, and the Moodle 5.3, 5.2 and 5.0 bundles (each from that
version's newest final release, see "Choosing Moodle versions" below),
rsyncs the static tree to `/srv/oer-sandbox/try/`, and prints the nginx
`location` block for `/try/`. `--clone-only` / `--build-only` stop early;
`--install-nginx` additionally writes the block to
`/etc/nginx/snippets/oer-sandbox-try.conf` (you still add the `include` line
to your vhost's `server {}` yourself — the script never edits a vhost).

**Re-runs only do what changed.** The service worker and shell are rebuilt
only when the playground's commit, its patches or Node changed. With
`--config`, each branch is skipped when nothing it depends on changed,
upgraded in place when the only change is plugins added or updated, and
rebuilt from scratch otherwise. The run ends with a per-branch line saying
which, and why (see "Re-runs" under `bake.sh` below). `--force` rebuilds
everything as a first run would. Nothing needs doing by hand after
`git pull`: the first run after an update of these scripts rebuilds fully,
since the scripts are one of the recorded inputs.

### Choosing Moodle versions (`BUNDLES`)

Each `BUNDLES` entry is one Moodle version (from the environment, or the
sandbox configuration's `BUNDLES=`, which the Exchange fills from its
"bundles" field):

| Entry | Builds |
|---|---|
| `5.3`, `5.3:latest`, `5.3-latest`, `MOODLE_503_STABLE` | the newest final release of 5.3 (`v5.3.2` on 2026-12-17), found with `git ls-remote --tags` on every run |
| `5.3:v5.3.1`, `MOODLE_503_STABLE:v5.3.1` | that tag (or any git ref), pinned |
| `5.3:tip`, `MOODLE_503_STABLE:tip` | the branch head, as every bundle did before 2026-12-17 |
| `main:tip` | Moodle's main branch (it has no releases, so bare `main` is refused) |

For example `BUNDLES="5.3 5.2 5.1 5.0"`. Every spelling becomes the branch
name (`MOODLE_503_STABLE`) internally, so the bundle directories, manifests
and the paths the Exchange launches are the same whichever you type.
"Final release" means `vX.Y.Z` tags only, never `-beta`/`-rcN`, compared
numerically. Following releases instead of the branch head means the weekly
commits Moodle adds to a stable branch rebuild nothing. A new point release
(5.3.3) is picked up by the next run without editing anything, and rebuilds
that branch in full, as a core change should. If GitHub cannot be asked
(no network), the run stops with an error: it never silently builds the
branch head instead. An unknown or malformed entry stops the run before
anything is built, naming the entry. `install.sh` prints what each entry
resolved to.

### Building with a downloaded sandbox configuration (`--config`)

This is the primary path for a sandbox that must ship with specific
language packs, site settings, or third-party plugins baked in, as
composed and downloaded from the Exchange's sandbox configuration admin
page (`local_oerexchange`'s `sandbox_config.php`):

```bash
scripts/install.sh --config oer-sandbox.conf
```

**If your Exchange serves a certificate the build host does not trust**, the
plugin downloads abort with `curl: (60) SSL certificate problem` and the whole
run stops (`INSTALL FAILED (exit 60) — NOTHING WAS DEPLOYED`, so the previous
sandbox is left intact). Point curl at the certificate rather than reaching for
`OER_INSECURE_TLS=1` — these downloads are plugin code baked into every trial:

```bash
CURL_CA_BUNDLE=/path/to/that-vhost.pem scripts/install.sh --config oer-sandbox.conf
```

Read the certificate path out of the vhost that actually serves the Exchange
(`ssl_certificate` in its nginx config) — it is per-machine and does change.

On a machine with **nothing** yet — no clone, no bundles, no deploy
target — this one command takes it all the way to a deployed, configured
sandbox:

```bash
PLAYGROUND_DIR=/tmp/oer-fresh/playground \
DEPLOY_TARGET=/tmp/oer-fresh/try \
WEB_OWNER= \
  scripts/install.sh --config /path/to/oer-sandbox.conf --build-only
```

(drop `--build-only` and `WEB_OWNER=` to also deploy and chown normally).
`--config` is parsed against a whitelist, never sourced (`common.sh`'s
`oer_load_config`) — an unknown key is a hard error naming the key, with a
did-you-mean, because a config generated by a newer Exchange meeting an
older script must fail loudly, not silently build the wrong bundle. For
each entry in `BUNDLES` (or the config's own `BUNDLES=`, which overrides the
default), `scripts/bake.sh` bakes the configuration into that branch and
builds its bundle, at the git ref the entry resolved to:

- `LANGPACKS` and `BAKE_PLUGINS_<branch>` (ZIP URL + sha256, verified —
  and the build aborts on a mismatch) are downloaded and injected into that
  branch's Moodle source checkout, at `oer-baked-lang/<code>/` and
  `<typedir>/<name>/` respectively — see "Baking language packs and
  plugins" above. A plugin's `PLUGIN_DIR_<type>_<name>_<branch>`, when the
  config has one, is its webroot-relative directory and overrides the core
  type map: it is how a sub-plugin of a non-core parent is placed
  (`vrroomruntime:companion` -> `mod/vrroom/runtime/companion`). It must be
  lowercase `[a-z0-9_]` segments ending in `/<name>`, or the bake refuses it.
  Plugins are injected shallowest first, so a parent never deletes a
  sub-plugin injected before it, and re-injecting a parent keeps the
  sub-plugin directories the config also names.
- `SITE_SETTING_<name>`, `SITE_FILTER_<name>` and `TRIAL_DEFAULT_LANG` are
  baked directly into that branch's install snapshot (`install.sq3`) before
  the bundle is packed: `bake.sh` generates the snapshot itself, edits the relevant `mdl_config` /
  `mdl_filter_active` rows directly with PDO/SQLite, computes the exact same
  cache fingerprint `build-moodle-bundle.sh` will compute for that same
  commit, and places the edited snapshot at that fingerprint's cache path —
  so the subsequent bundle build reuses it (a cache **hit**) instead of
  regenerating a settings-less one. This is why the source fetch and the
  bundle build must use the **same** `GIT_REF`: `install.sh` resolves it once
  and `bake.sh` passes it to both, then checks that the packed bundle carries
  exactly the snapshot it built.

A successful deploy writes `assets/oer-bundle-stamp.json` to
`$DEPLOY_TARGET` — `{"stamp", "built", "bundles", "langpacks"}` — a
separate file from the playground's own `assets/build-version.json`, so
this contract isn't coupled to upstream's. It is written only after
`deploy.sh` succeeds (never on a `--build-only` or failed run), so the
Exchange can fetch it and trust that a stamp present means that
configuration genuinely reached `$DEPLOY_TARGET`.

The build needs real memory: the php-worker esbuild bundle (several
PHP-WASM runtimes) has been OOM-killed on a small production server —
the symptom is esbuild dying with `Error: The service was stopped` right
after `Built sw.bundle.js`. Have ~4 GiB of memory+swap available;
`install.sh` warns before building if there is less.

`install.sh` also installs the software the build needs, idempotently:
each of `git`, `rsync`, `zip`, `node`+`npm`, and a PHP CLI with the
`sqlite3` extension (install-snapshot generation) is probed first and
apt-installed only if missing, so a machine that already has everything
is never touched and a re-run only fills gaps. On a non-apt system the
script instead lists the missing packages and exits. **Node must have
native zstd (Node ≥ 22.15; upstream CI builds on 24)** — the script
probes the capability itself and refuses with install instructions if
it's absent, because distro-packaged Node (Debian stable ships 20.x) is
too old and the bundle packer dies late in the build without it. PHP 8.4
works fine despite
the playground Makefile's `check-php` target insisting on 8.3 — that
check is CI-parity only, not a real constraint, which is why the scripts
call `npm run bundle` directly instead of going through `make`.

Overridable settings (full list in `scripts/common.sh`):

| Variable | Default | Meaning |
|---|---|---|
| `PLAYGROUND_REPO` | `https://github.com/ateeducacion/moodle-playground.git` | Playground git URL |
| `PLAYGROUND_REF` | see "Source pin" below | Commit/tag to build from |
| `PLAYGROUND_DIR` | `<this repo>/playground` | Clone location (reuse an existing clone by pointing this at it) |
| `BUNDLES` | `MOODLE_503_STABLE MOODLE_502_STABLE MOODLE_500_STABLE` | Moodle versions to build: `5.3`, `5.3:tip`, `5.3:v5.3.1`, ... (see "Choosing Moodle versions"; a bare version or branch name means its newest final release; the sandbox configuration's own `BUNDLES=` overrides this) |
| `DEPLOY_TARGET` | `/srv/oer-sandbox/try` | Where the static tree is rsynced |
| `TRY_LOCATION` | `/try/` | URL path nginx serves it at |
| `WEB_OWNER` | `www-data:www-data` | Ownership of the deployed tree (empty = skip chown) |
| `PHP_BIN` | `php` from `PATH` | PHP CLI for snapshot generation |

To rebuild/redeploy later, rerun `install.sh` (an existing clone is
fetched, not re-cloned) or run `scripts/deploy.sh` alone if the bundles
are already built.

### Baking language packs and plugins (`scripts/bake.sh`)

`GIT_REF=<ref> scripts/bake.sh <MOODLE_BRANCH>` injects the language packs
and plugins a loaded config asks for into that branch's Moodle source
checkout, builds the install snapshot itself (with the plugins installed and
the settings applied), places it where the playground's bundle build finds it
as a cache hit, and runs that build. It is normally invoked by
`install.sh --config` (see below), not run by hand. The playground's own
snapshot cache cannot be trusted for a baked branch, because its fingerprint
covers neither plugins nor settings. `bake.sh` keeps its own record instead.

**Re-runs: skipped, incremental or full.** Each bake records what it was
built from in `playground/.cache/oer-bake/<branch>/`, with a copy of the
snapshot it shipped, and publishes the same summary next to the bundle as
`assets/oer-bake/<branch>.json`. The record covers the Moodle commit, the git
ref, the playground's commit and local patches, these scripts, the PHP
version, each language pack's content, the settings, and every plugin's
directory, type, name and sha256. The next run compares:

- **Nothing changed**, and the bundle it shipped is untouched: the branch is
  **skipped**. Nothing is downloaded, installed or packed (language packs
  get only a conditional request, to notice an updated pack).
- **Only plugins added or updated** (the case of allowing one more plugin on
  the Exchange): **incremental**. The plugin is put into the source tree and
  Moodle's own `admin/cli/upgrade.php` runs against the last snapshot, so only
  that plugin is installed or upgraded. Everything the playground's snapshot
  script does after its install still runs on the result: defaults for the
  new settings, the version hashes, the task drain that rebuilds theme CSS,
  the DI container, the RequireJS combine (which now includes the new
  plugin's JS) and the localcache seed
  (`scripts/oer-incremental-php.sh` explains the mechanism).
- **Anything else** (first run, `--force`, a new Moodle release, a changed
  playground, script, language pack or setting, a plugin removed or moved):
  **full** rebuild of that branch, as before.
- The bundle was replaced by something else since (someone ran
  `npm run bundle` by hand): **repacked** from the saved snapshot.

Whatever the mode, the snapshot is checked against the source tree before it
is packed (`scripts/oer-check-snapshot.php`: core and every baked plugin and
sub-plugin must be registered at exactly the version its `version.php`
declares). The packed bundle must then carry that exact snapshot. An
incremental build that fails either check falls back to a full one. Packing
the bundle (zip + tar.zst of the whole tree) is the part an incremental
build cannot avoid; the Moodle install it saves is the larger part.

**Downloads are cached.** Plugin ZIPs are kept in
`playground/.cache/oer-downloads/plugins/<sha256>.zip`. The config carries the
checksum, so a plugin that has not changed is never fetched again, and a
changed one can never be served stale. Language packs are revalidated with
`curl -z` (a conditional GET).

**The config is the truth, so each run sweeps first.** The Moodle source
checkout is a cache that survives between builds, and it is refreshed with
`git reset --hard`, which never removes untracked files — so before injecting
anything, `bake.sh` deletes every plugin and language pack an earlier run
injected that the current config no longer names. Without that sweep, dropping
a plugin from the Exchange's allowlist has no effect on this machine: the old
copy is baked into every later bundle, silently when it installs, and as a
build failure naming a plugin absent from the config when it does not. A plugin
counts as "injected by us" when its directory is untracked in the checkout and
carries a `version.php`, which is why a source tree that is not a git checkout
is reported and left alone rather than swept on a guess.

**What it removes.** Without baking, a language pack is downloaded through
the browser's CORS proxy at every trial boot, and a third-party plugin is
installed via the WASM runtime's `upgrade_noncore()` path, which does not
reliably complete its DB registration (see the "Status" section's
`mod_quizquest` writeup). Baking removes both: the pack ships inside the
bundle at `oer-baked-lang/<code>/` (no runtime download at all), and a
baked plugin goes through the same real, non-WASM
`admin/cli/install_database.php` path that installs every core table, so
its DB registration is as reliable as core's own.

**Measured bundle-size delta.** Baking one language pack (`ja`) and one
plugin (`mod_quizquest`) into the `MOODLE_502_STABLE` bundle grew the
shipped `tar.zst` from 49,355,412 bytes (60,288 files) to 50,642,454 bytes
(61,716 files) — **+1,287,042 bytes (≈1.23 MiB), +1,428 files** (measured
2026-07-31, a real `npm run bundle` run, not an estimate).

### Patches applied to the clone (`scripts/patch-playground.mjs`)

This repo does not vendor the playground source, so an upstream default
that has to change cannot simply be edited in a tracked file — it has to
be re-applied to every clone. `install.sh` runs
`scripts/patch-playground.mjs` immediately after the checkout, before
anything is built from the clone (`bake.sh` hashes some of these files
into the snapshot-cache fingerprint and `build-worker` compiles others
into the worker bundle, so patching later would be invisible or
half-applied). Each edit is an exact multi-line string match that must
occur **exactly once**; anything else — anchor gone, anchor ambiguous,
file missing — aborts the build with the anchor text and what to fix,
rather than shipping a sandbox silently missing the change. Re-running is
a no-op (each replacement carries an `OER-SANDBOX PATCH` marker), and
`install.sh` restores only the patched paths before its checkout, never a
blanket `git reset --hard` — `PLAYGROUND_DIR` may point at a clone you
also work in. `scripts/selftest.sh` covers both the success and the
failure paths.

Keep this list as short as possible and prefer configuration over
patching: every entry is a maintenance cost paid on each `PLAYGROUND_REF`
bump.

| File | Change | Why |
|---|---|---|
| `src/blueprint/steps/moodle-restore.js` | Raise `MAX_BROWSER_BACKUP_BYTES` from 50 MiB to `OER_FAST_DOWNLOAD_MAX_MB` (default **384**) | That constant is not a "can this be restored" limit — over it, the restore step falls back to downloading the `.mbz` *inside* PHP over the tcpOverFetch bridge, which works but is roughly 35x slower and reports **no progress at all**. Measured against the OER Exchange on 2026-08-02: a 359 MB course booted on the fallback path in **4 min 15 s**, of which 3 min 54 s was that silent download; with the budget raised, the same course booted in **23.8 s** with a percentage readout throughout. The cost is memory — the fast path buffers the file in a JS chunk array and then copies it into one `Uint8Array` before writing it to MEMFS, so peak use is roughly 3x the file size. 384 MiB is comfortable on a desktop and unreasonable on a phone; lower it for a deployment whose visitors are mostly on small devices (`OER_FAST_DOWNLOAD_MAX_MB=128 scripts/install.sh --config …`). The proper fix is to stream chunks straight into MEMFS — no 2x buffer, progress at any size — which is worth sending upstream; this patch is the cheap half of it. **Keep the Exchange's `sandboxwarnbytes` setting in step with this number**, or it will warn about resources this sandbox now handles quickly. |
| `src/runtime/config-template.js` | Stop `config.php` assigning `$CFG->langmenu` | Anything assigned in `config.php` becomes a **forced** setting — `lib/setup.php` captures the whole `$CFG` into `$CFG->config_php_settings` and `get_config()` prefers it over the database row. Upstream's `$CFG->langmenu = 0` therefore silently overrode the `langmenu` row that `SITE_SETTING_langmenu=1` bakes into `install.sq3`: the setting was applied, stored correctly, and then ignored, so a trial with a baked language pack had no way to offer the switcher. Leaving it unset makes `langmenu` an ordinary site setting, decided by the sandbox configuration (and still changeable by an admin inside the trial). A configuration that does not set it keeps upstream's behaviour. |
| `playground.config.json` | Strip upstream's `sentry.dsn` block | Upstream ships its own Sentry ingest DSN in the config (their #286 / ADR-0028), and `deploy.sh` rsyncs the file verbatim — without this edit every trial visitor's browser errors (tagged with runtime, Moodle branch and PHP version) would be reported to the upstream project's Sentry account. Their client is a no-op when `config.sentry.dsn` is unset, so removing the block disables it completely. The DSN is part of the patch anchor on purpose: if upstream rotates it, the build stops and a human re-checks what changed around monitoring. |

### Source pin

`PLAYGROUND_REF` defaults to `6b0e9f7514825a27784bf68fffad6bef8290dc2c`
(upstream `main` as of 2026-10-07). The `78d8955..6b0e9f7` diff (21
commits, 63 files, +1499/-2831) was assessed 2026-10-07:

- **#328 `Add Moodle 5.3 stable support and retire the 5.3 beta channel`
  (`45bda69`) and #329 `make Moodle 5.3 LTS the default branch`
  (`c457412`) — the reason for this bump.** #328 replaces the pinned
  `MOODLE_503_BETA` entry (`gitRef: v5.3.0-beta`, their ADR-0030) with a
  real `MOODLE_503_STABLE` one (`gitRef: MOODLE_503_STABLE`, PHP 8.3/8.4)
  and relabels `main` as 6.0dev, which is what makes
  `BUNDLES=... MOODLE_503_STABLE` buildable at all.
- **#329 also carries the fix that makes a local patch the wrong answer
  here.** Moodle 5.3+ `core\composer` reads `composer.lock` on every admin
  tree build (`admin/settings/server.php` checks `league/oauth2-server`),
  and `build-moodle-bundle.sh` used to exclude `composer.lock` from the
  bundle zip — so a 5.3 bundle built from the old pin boots, but every
  *Site administration* page throws "Package 'league/oauth2-server' not
  found in composer.lock". #329 stops excluding it. Adding a
  `MOODLE_503_STABLE` entry to the old pin via `patch-playground.mjs`
  would have shipped exactly that defect; this is why the 5.3 channel
  arrived as a pin bump and not as a sixth patch.
- #329 additionally moves the **default** branch to 5.3: `DEFAULT_BRANCH`
  in `build-moodle-bundle.sh` (so `assets/manifests/latest.json` is now a
  copy of the 5.3 manifest, not the 5.0 one), `DEFAULT_MOODLE_BRANCH` in
  the resolver, `playground.config.json`, and the default/fallback
  blueprints. A bare visit to the sandbox therefore boots 5.3 now; the
  Exchange's own links are unaffected, because `sandbox_launch.php` always
  names a branch (`playground::map_branch()`).
- Runtime hardening, no behaviour change we depend on: #318 (worker request
  queue keeps working when the error path throws, config fetch no longer
  memoises a failure, install check), #320 (shell and Service Worker
  messaging), #322 (proxy worker's Nextcloud share mode and repo input),
  #319 (one PHP single-quote escape helper, now also used by the
  post-restore plugin re-registration), #315 (dead code: unused entry
  point, config-template copy, legacy patches, DDL probe), #317 (tests for
  the SW's URL/HTML rewrite helpers), #316 (Biome 2.5 migration).
  Dependencies: two php-wasm group rounds (#325, #331), Biome dev bumps,
  pinned CI actions (#321, #324, #330) and vendored agent skills (#313,
  #314, #333) — no runtime code in the last group.
- **Our five patches all still apply** at the new pin:
  `patch-playground.mjs` reported "5 applied, 0 already present" on the
  fresh checkout, even though upstream touched four of the five files
  (`src/runtime/config-template.js`, `php-worker.js`,
  `playground.config.json`, `scripts/patch-moodle-source.sh`). The
  null-body bridge patch is **still needed**: upstream's `php-worker.js`
  changes in this range are the `escapePhp` helper and the queue `catch`,
  not the null-body serialization path.
- `bake.sh`'s copy of the snapshot fingerprint still lines up: the
  snapshot-caching section of `build-moodle-bundle.sh` is unchanged across
  the range (its only diffs are the `composer.lock` exclusion and
  `DEFAULT_BRANCH`), and `generate-install-snapshot.sh` /
  `generate-component-cache.php` are untouched. `patches/moodle/*` and
  `patch-moodle-source.sh` *did* change, which changes the fingerprint's
  **value** — so every branch's cached snapshot is regenerated once on the
  next build — but not the algorithm both sides compute.

The `f3e8662..78d8955` diff (22 commits) was assessed 2026-09-17:

- **#291, `fix: harden runtime against Sentry-reported crashes` — the
  reason for this bump.** It fixes five runtime crash paths, one of which
  was live here: `phpResponseToResponse()` built
  `new Response(bytes, {status})` unconditionally, so a PHP reply on a
  null-body status (304, 204, …) threw
  `TypeError: Response with null body status cannot have body` and the
  worker answered **500** instead. Measured on the deployed `f3e8662`
  build, 2026-09-17: a conditional GET (`If-Modified-Since` in the
  future) for `theme/yui_combo.php?rollup/3.18.1/yui-moodlesimple-min.css`
  returned `500` with that TypeError as its body, on **both** the 5.2.3
  and the 5.0.10 bundle (so it is a runtime defect, not a Moodle-version
  one). The commit also skips a malformed response header instead of
  aborting the whole response, guards `navigator.serviceWorker` for iOS
  private browsing, passes upstream 401/403/404/410/429 through the addon
  proxy, and names the asset + boot phase in network-level fetch errors.
- #309 experimental Moodle 5.3 beta support: adds a `MOODLE_503_BETA`
  entry to `src/shared/version-resolver.js` (pinned to the `v5.3.0-beta`
  tag per their ADR-0030) and makes `fetch-moodle-source.sh` read
  `GIT_REF` from that metadata. Opt-in only — every existing branch entry
  carries `gitRef: "<branch>"`, so `MOODLE_502_STABLE`/`MOODLE_500_STABLE`
  resolve exactly as before, and `BUNDLES` here does not list the beta.
  `build-moodle-bundle.sh` now records the resolved Moodle **commit** in
  the manifest's `source.url` instead of the branch name (better
  provenance; no build-behaviour change).
- php-wasm 3.1.49→3.1.53 (four packages, four Dependabot rounds),
  zstddec 0.2.0→0.3.1, and dev-only bumps (biome, @playwright/test,
  concurrently). The rest is documentation and vendored agent skills
  (`.agents/`, `.claude/skills/`) plus CI workflow pinning — no runtime
  code.
- Verified UNCHANGED across the range: all four patched files
  (`patch-playground.mjs --list`), so the patches apply as-is, and
  `src/blueprint/`, so the blueprint contract holds. Every input to
  `bake.sh`'s copy of the snapshot fingerprint is unchanged too —
  `generate-install-snapshot.sh`, `patch-moodle-source.sh`,
  `generate-component-cache.php` and `patches/` — so the cache-hit
  mechanism still lines up. `scripts/build-moodle-bundle.sh` did change
  (the one-line `source.url` above), but it is not hashed into that
  fingerprint, so it cannot move it.

The `2707585..f3e8662` diff was assessed 2026-08-19: Sentry error monitoring (#286 — neutralised by the
`playground.config.json` patch above), build identification + cache
versioning (#287 — versioned SW caches, so clients pick the new build up
cleanly), Shell UI v2 (#284), MySQL-function emulation in the SQLite
driver patch (#278), the `MOODLE_502_STABLE` build no longer forcing the
`v5.2.0` tag (#285 — which is why `BUNDLES` above no longer pins it), and
php-wasm 3.1.45→3.1.49 plus dev-dependency bumps. `src/blueprint/` and
`scripts/build-moodle-bundle.sh` were verified UNCHANGED across that
range, so the blueprint contract and `bake.sh`'s snapshot-fingerprint
parity hold. Earlier pins: `2707585` (2026-07-27, dependency housekeeping
only), `8d9c59b` (2026-07-18, first live-verified deployment). Bump the
pin deliberately, after checking the upstream diff — not by pointing it
at `main`.

## nginx

`scripts/nginx-try-conf.sh` prints the `location ^~ /try/ { ... }` block
(paths substituted from the environment); `--install` writes it to
`/etc/nginx/snippets/oer-sandbox-try.conf`. Either way it must be
included **inside** the `server {}` block that serves the site, before
any PHP handling — the `^~` modifier is what stops a same-vhost Moodle's
PHP regex locations from capturing `/try/*` requests.

It also emits the **FastCGI response-header buffers** the Exchange needs.
`local/oerexchange/sandbox_launch.php` redirects here with the whole trial
blueprint base64-encoded into the `Location:` header — 3.5 KB for a course
resource, 6.2 KB for an activity one — and nginx's default
`fastcgi_buffer_size` of one 4k memory page rejects that with *"upstream sent
too big header"*, so the visitor gets a **502**. Course trials fail
intermittently at the default, activity trials every time. Keep that stanza
when this vhost also serves the Exchange (the usual case); move it to the
Exchange's own vhost when they are separate.

**If the vhost already carries a hand-written fix for this**, as an exact-match
`location = /local/oerexchange/sandbox_launch.php` with its own
`fastcgi_buffers`, remove it when you adopt the generated stanza. A location's
own values override the server-level ones for exactly the request that needs
them, so keeping both leaves the older, smaller buffers in force where they
matter. (This is also why the stanza does not set `fastcgi_busy_buffers_size`:
that one *is* inherited into such a location while `fastcgi_buffers` is not,
and the mismatch makes `nginx -t` fail outright rather than degrade.)

One companion directive is deliberately **not** emitted, because a snippet
included at `server {}` level is the wrong place for it:
`large_client_header_buffers` (default `4 8k`) governs the *request line*,
which is where that same ~6 KB URL arrives on the very next hop — too long a
request line is a **414**. nginx reads the request line before `Host` has
selected a virtual server, so a server-level value may silently defer to the
default server's, and `nginx -t` accepts it there without complaint. Set it in
`nginx.conf` at `http {}` level instead: `large_client_header_buffers 4 16k;`.
The generated block says all of this inline too.

## Status (2026-07-19; scripts reworked 2026-07-31; `--config` added 2026-07-31; pin bumped 2026-09-17)

**2026-09-17, pin bump to `78d8955` + a fifth patch**: full
`install.sh --config` rebuild at the new pin, config rendered live from the
Exchange (stamp `cfg-f5764281c2d3`, unchanged since the 2026-09-17 morning
build), both branches producing genuine snapshot cache hits
(`3fef2ed…-8130f787310bdc7b-0589acb9f13910d9` for 5.2,
`662f6cc…` for 5.0), releases unchanged at 5.2.3+ (Build 20260916) and
5.0.10 (Build 20260914), and the deployed stamp re-verified as a MATCH
against `config::current()['stamp']` through `bundle_stamp::deployed()`
with the `sandboxbundlestamp` MUC cache purged first.

The bump was made **to fix live breakage**, not for housekeeping: upstream
#291 repairs the runtime crash on a null-body HTTP status. It turned out to
fix only half of it, so this rebuild also carries the new fifth patch
(`php-worker.js`, `serializeResponse`) — see the patch table. Evidence, same
conditional GET for `theme/yui_combo.php` with a future `If-Modified-Since`,
measured inside a booted trial:

| Deployed build | Result |
|---|---|
| `f3e8662` (pre-#291) | **500** in 19 ms, body `TypeError: Response with null body status cannot have body` — reproduced on the 5.0.10 bundle too, so it was never Moodle-version-specific |
| `78d8955`, upstream fix only | **no reply at all** — still open when the 30 s probe budget expired, and its 504 safety net is disarmed because the throw lands after `clearTimeout` |
| `78d8955` + fifth patch | **304**, 0 bytes, 1.2 s — correct. Control in the same run: a plain (unconditional) GET of the same URL still returns 200 with 2910 bytes |

Two things found while bumping: npm's **upgrade** path inside a VirtualBox
shared folder half-finishes and leaves package directories
empty, which kills the worker esbuild with `Could not resolve
"./jspi/php_8_1.js"` — delete `node_modules` (the `rm -rf` itself needs a
retry) and re-run; and — the one to remember when deploying — **a visitor
whose boot broke once keeps the OLD service worker in control, and no later
deploy fixes it.** A profile sent through the broken build never booted
again, not even after the fixed build was deployed (481 s, empty shell),
with its active worker still `sw.bundle.js?build=<the old build>` while a
cache belonging to the new build sat beside it: the new worker installs but
never becomes the controller, so `skipWaiting()`/`clients.claim()` in the
new code never run. Recovery is a **site-data reset**, not a reload —
`getRegistrations()` → `unregister()` plus deleting every `caches` key, then
reload, booted in 9.1 s on the new build. A profile whose previous visit was
on a *working* build crossed the same deploy cleanly (12.1 s, new worker
adopted), and a fresh profile boots in ~9 s, so only visitors who met a
broken build need this. Also: **a fresh Playwright profile cannot detect
this class of problem** — verifying a deploy for returning visitors needs a
persistent profile seeded beforehand, checking the active worker's
`scriptURL` (it carries `?build=`) and `caches.keys()`.

**2026-08-19, pin bump to `f3e8662`**: full `install.sh --config` rebuild at
the new pin (Moodle 5.2.1 pinned by the saved Exchange configuration + 5.0
branch tip, which had moved to 5.0.9), all three patches applied (the new
Sentry strip included), both baked-settings snapshots produced genuine cache
hits, and the baked plugin + `ja` pack were confirmed inside the packed
bundles themselves. Deployed and live-verified: a real Try-it launch from
the Exchange booted the restored course in the browser, and the recorded
request hosts contained no Sentry endpoint (`vagrant.wisecat.net` plus the
blueprint editor's pre-existing CodeJar CDN loads only). Found and fixed
while bumping: `npm install` rewrites `package-lock.json` when the local
npm serialises lockfile metadata differently, which aborted the pin-bump
checkout — `install.sh` now restores the lockfile alongside the patched
files before checkout.

**2026-07-31, `--config`**: a full fresh `install.sh --config <file>
--build-only` run (no pre-existing clone, `PLAYGROUND_DIR`/`DEPLOY_TARGET`
pointed at empty scratch directories) was run end-to-end and its artefacts
individually verified — the clone at the pinned ref, `bake.sh` fetching
Moodle source at the *same* `GIT_REF` the subsequent bundle build uses
(confirmed this matters for real: `MOODLE_502_STABLE`'s default pin
`v5.2.0` resolves to a different commit than the branch tip on this
machine), `oer-baked-lang/ja/langconfig.php` and `mod/quizquest/` present
in the branch checkout and in the packed bundle itself, the baked settings
(`filterall`, `stringfilters`, the `multilang` filter, `lang`) present in
the *shipped* `install.sq3` (byte-identical to what `bake.sh` cached — a
real cache **hit**, not a silent regeneration), and, with the deploy step
included, `assets/oer-bundle-stamp.json` present at the deploy target
carrying the same stamp as the config file. A deliberately corrupted
`PLUGIN_SHA256_*` was confirmed to abort the build rather than injecting an
unverified plugin. See `scripts/bake.sh` and `scripts/bake-settings.php`.

**2026-07-31, rework**: the scripts were made machine-portable (self-cloning
install, parameterized paths, generated nginx config, idempotent
prerequisite installation). Verified that day: `install.sh --clone-only`
against upstream GitHub (fresh clone and re-run/fetch, pinned commit
resolves), the nginx output with default and overridden paths, and
`deploy.sh`'s rsync/excludes and its refuses-unbuilt-clone guard, all
against scratch directories. A full fresh `npm install` + bundle build
driven by the wrapper is now verified too (see the `--config` paragraph
above, which exercises exactly that path). The section below predates the
rework and is retained as history of what was verified live; one part of
it is now known stale — see the correction inline.

Deployed and verified end-to-end, including the actual in-browser WASM boot:

- Static assets (bundles, manifests, `sw.bundle.js`, shell) serve correctly
  under `https://vagrant.wisecat.net/try/` (curl-verified, all 200s).
- The Service Worker registers with the correct scope and the shell →
  remote.html → nested runtime iframe chain resolves correctly, confirmed
  in a real headless Chromium session (Playwright).
- The Exchange's `sandbox_launch.php` produces a correctly-formed launch
  URL end-to-end over real HTTP: signed download URL, base64-encoded
  blueprint (`installMoodle` → `login` → `restoreCourse` →
  `landingPage`), verified by decoding the redirect Location header.
- **The in-browser boot itself now completes** — verified live,
  2026-07-18, in a real (non-headless-flagged) Chromium/Playwright session:
  progress reaches 100% with the status line "Moodle bootstrapped for PHP
  8.3 + Moodle 5.2.x" in under 10 seconds, already logged in with the
  shared resource restored. An earlier session on the same day did hit a
  `net::ERR_ABORTED` manifest-fetch failure described in prior revisions of
  this file as unexplained flakiness. **Correction: it
  is understood now** — the test server's self-signed certificate blocks the
  Service Worker's own script fetch, and Playwright's `ignore_https_errors`
  does not cover Service Worker script loads. Launch headless Chromium with
  `--ignore-certificate-errors` (not just an ignore-cert *context* option)
  and the boot completes reliably in ~15s; a deployment with a real
  certificate is unaffected either way.
- **Third-party plugins installed at trial *runtime* are still not
  reliable — but a plugin can now be baked into the bundle at *build*
  time instead, which fully works.** Originally found live, 2026-07-19,
  with `mod_quizquest`: even after fixing a real bug in the Exchange's
  blueprint-building code (`installMoodlePlugin` never told the sandbox
  which plugin type/name to install), the plugin's *files* would install
  into the WASM instance at runtime while its *database* installation
  (tables, capabilities, full registration) did not reliably complete —
  Moodle's own `upgrade_noncore()` running inside the booted WASM PHP
  instance is the fragile step, not anything in this repo or in the
  plugin itself (`mod_quizquest` installs cleanly via the normal
  `admin/cli/upgrade.php` path on two real, non-WASM MariaDB sites).

  **The real fix**: `scripts/build-bundle-with-plugins.sh` injects a
  plugin's source into the Moodle checkout *before* the bundle's baseline
  `install.sq3` snapshot is generated — that snapshot is produced by
  Moodle's real, native CLI installer running on ordinary (non-WASM) PHP
  on the build machine, the exact same reliable path that installs every
  core table. A plugin baked in this way never touches the fragile
  runtime upgrade path at all. Verified three independent ways for
  `mod_quizquest` on the deployed `5.2` bundle: direct sqlite3 inspection
  of the snapshot (all 5 `mdl_quizquest*` tables present, a real
  `config_plugins` version row), a fresh boot's own `admin/plugins.php`
  showing "Enabled" with an Uninstall action (not "Additional / To be
  installed"), and a full live Try-it round trip on a whole-course
  resource completing end-to-end with the restored course, quiz, and both
  Quiz Quest activities all present and clickable.

  **Remaining caveat** (unrelated to the plugin-install fix): a
  **single-activity** `mod_quizquest` share still fails inside the
  sandbox — this is the sandbox-specific manifestation of `mod_quizquest`'s
  own already-documented question-category relocation limitation (see
  WALKTHROUGH.md Part 4), not a plugin-install problem; the plugin is
  confirmed fully installed either way. Share the whole course if you
  want a Quiz Quest activity to Try It cleanly.

  **Adding another baked-in plugin later**: run
  `BRANCH=MOODLE_502_STABLE scripts/build-bundle-with-plugins.sh
  mod:yourplugin:/path/to/its/repo`, then add an entry to
  `local_oerexchange`'s `playground::BAKED_IN_PLUGINS` for that branch —
  but only *after* verifying it actually works live (all three checks
  above), the same discipline that caught this fix not actually working
  the first time it was attempted.

## Acknowledgments

This sandbox is a thin deployment wrapper — all of the actual hard work of
running Moodle inside a browser is somebody else's, and it deserves credit:

- **[Moodle Playground](https://github.com/ateeducacion/moodle-playground)**
  (also home to the Playground.com family for Omeka S and eXeLearning) is
  the project this deploys. All in-browser Moodle boot, blueprint
  provisioning, and service-worker/bundle machinery is theirs — we only
  build and rsync their static output to `/try/`. Live demo and docs at
  [moodle-playground.com](https://moodle-playground.com/).
- Moodle Playground itself runs on
  **[WordPress Playground](https://github.com/WordPress/wordpress-playground)**'s
  `@php-wasm/web` PHP-in-WebAssembly runtime — the foundational piece that
  makes any of this possible in a browser tab at all.
- **[Moodle™](https://moodle.org)** is a registered trademark of Moodle Pty
  Ltd; used here (as upstream also does) to refer to the LMS this sandbox
  runs, not to imply endorsement.

## License

GPL-3.0-or-later, matching the upstream `moodle-playground` project.
