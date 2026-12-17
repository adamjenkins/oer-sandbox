#!/bin/bash
# Bakes a loaded config's language packs, plugins and site settings into one
# branch's bundle and builds that bundle, doing only the work the config's
# changes need. Assumes oer_load_config (common.sh) has already run and exported
# LANGPACKS, BAKE_PLUGINS_<series>, PLUGIN_ZIP_*, PLUGIN_SHA256_*, PLUGIN_DIR_*,
# SITE_SETTING_*, SITE_FILTER_* and TRIAL_DEFAULT_LANG.
#
# Usage: scripts/bake.sh <MOODLE_BRANCH>
#   e.g. GIT_REF=v5.3.2 scripts/bake.sh MOODLE_503_STABLE
#   GIT_REF is the ref to build. install.sh resolves it from BUNDLES (by default
#   the newest final release). The same ref is used for the source fetch here and
#   for the bundle build this script runs, so both see the same commit.
#
# Environment:
#   OER_FORCE=1             rebuild from scratch, whatever the recorded state says
#   OER_BAKE_REPORT=<file>  append one summary line per branch (install.sh prints it)
#
# Per branch it decides one of (oer_bake_decide, common.sh):
#   skip         every input is the same as at the last successful bake and the
#                bundle it shipped is untouched: nothing is downloaded,
#                installed or packed
#   incremental  only plugins were added or updated: the last bake's install
#                snapshot is upgraded with Moodle's own admin/cli/upgrade.php
#                (scripts/oer-incremental-php.sh), not reinstalled
#   repack       nothing changed but the shipped bundle was replaced: the saved
#                snapshot is packed again, no install
#   full         anything else: first run, --force, a new Moodle commit, a
#                playground/script/langpack/setting change, a plugin removed
# The inputs are the Moodle commit, the build ref, the playground's commit and
# local patches, these scripts, the PHP version, every langpack's content, the
# settings, and each plugin's directory, type, name and sha256. They are
# recorded in $PLAYGROUND_DIR/.cache/oer-bake/<branch>/ with a copy of the
# snapshot that was shipped, and published next to the bundle as
# assets/oer-bake/<branch>.json.
#
# Safety: whatever the mode, the snapshot is checked against the source tree
# before packing (scripts/oer-check-snapshot.php: core and every baked plugin
# and sub-plugin registered at its version.php version). The packed bundle must
# carry exactly that snapshot. An incremental build that fails either check
# falls back to a full one. Nothing is shipped whose database disagrees with
# its files.
set -euo pipefail
SCRIPT_DIR="$(cd -- "$(dirname -- "$0")" && pwd)"
source "$SCRIPT_DIR/common.sh"

BRANCH="${1:?Usage: $0 <MOODLE_BRANCH>}"

if [ ! -d "$PLAYGROUND_DIR/.git" ]; then
  echo "ERROR: no playground checkout at $PLAYGROUND_DIR — run install.sh first" >&2
  exit 1
fi
require_cmd curl
require_cmd unzip
require_cmd rsync

# Never let relaxed TLS verification be silent: the operator should see it in
# the build log of every bundle it produced.
if [ "${OER_INSECURE_TLS:-0}" = "1" ]; then
  echo "WARNING: OER_INSECURE_TLS=1 — plugin downloads will NOT verify the" >&2
  echo "         Exchange's TLS certificate. Intended for a development or" >&2
  echo "         internal Exchange with a self-signed certificate. Each" >&2
  echo "         download is still checksum-verified against the config." >&2
fi

# The allowlist's moodlebranch column stores "5.2"-style strings, and
# config::render() keys BAKE_PLUGINS_<moodlebranch> on that raw value
# (moodle-local_oerexchange allowlist_manager::is_valid_branch(),
# classes/local/sandbox/config.php), so the same form is derived here from the
# canonical branch name (common.sh oer_branch_to_bundle, which mirrors
# playground.php branch_to_bundle()).
BUNDLE_BRANCH="$(oer_branch_to_bundle "$BRANCH")"

report() {
  echo "== $BRANCH${GIT_REF:+ ($GIT_REF)}: $1 ==" >&2
  if [ -n "${OER_BAKE_REPORT:-}" ]; then
    printf '%s%s: %s\n' "$BRANCH" "${GIT_REF:+ ($GIT_REF)}" "$1" >>"$OER_BAKE_REPORT"
  fi
}

echo "== Fetching/updating Moodle source for $BRANCH${GIT_REF:+ at $GIT_REF} ==" >&2
MOODLE_DIR=$("$PLAYGROUND_DIR/scripts/fetch-moodle-source.sh" "$BRANCH")
echo "Source at: $MOODLE_DIR" >&2

# Moodle 5.1+ nests the docroot under public/.
if [ -d "$MOODLE_DIR/public" ]; then
  WEBROOT="$MOODLE_DIR/public"
else
  WEBROOT="$MOODLE_DIR"
fi

TMPDL=$(mktemp -d)
cleanup_tmpdl() { rm -rf "$TMPDL"; }
trap cleanup_tmpdl EXIT

DL_CACHE="$PLAYGROUND_DIR/.cache/oer-downloads"
STATE_DIR="$PLAYGROUND_DIR/.cache/oer-bake/$BRANCH"

# --- Language packs: bring the download cache up to date ----------------------
# download.moodle.org's langpack directories are keyed by Moodle series (e.g.
# "5.2"). Revalidated with curl -z on every run that gets this far, so an
# updated pack is noticed (its sha256 is an input below) and an unchanged one
# costs a conditional request, not a download.
LANG_INPUTS=""
for code in ${LANGPACKS:-}; do
  if ! [[ "$code" =~ ^[a-z][a-z0-9_]*$ ]]; then
    echo "ERROR: invalid language pack code '$code'" >&2
    exit 1
  fi
  if [ -z "$BUNDLE_BRANCH" ]; then
    echo "ERROR: cannot derive a Moodle series from branch '$BRANCH' to fetch langpack '$code'" >&2
    exit 1
  fi
  echo "== Language pack $code (series $BUNDLE_BRANCH) ==" >&2
  LANGZIP="$DL_CACHE/langpacks/$BUNDLE_BRANCH/$code.zip"
  oer_fetch_revalidated "https://download.moodle.org/download.php/direct/langpack/$BUNDLE_BRANCH/$code.zip" "$LANGZIP"
  LANG_INPUTS="${LANG_INPUTS}langpack_${code}=$(oer_sha256 "$LANGZIP")"$'\n'
done

# --- Plugins: resolve where each one goes ---------------------------------------
# oer_varname (common.sh) mirrors the sanitization oer_load_config applied
# when storing this key — BUNDLE_BRANCH's dot ("5.2") is not legal in a bash
# identifier, so both sides must transform it the same way.
PLUGIN_SPECS_VAR="$(oer_varname "BAKE_PLUGINS_${BUNDLE_BRANCH}")"
PLUGIN_SPECS="${!PLUGIN_SPECS_VAR:-}"

# Every spec is resolved and validated before anything is swept, downloaded
# or written, so a bad config fails with nothing deleted or half-written. A
# plugin's directory is its PLUGIN_DIR_<suffix> when the config carries one:
# the Exchange sends it for every baked plugin, and it is the only way to place
# a sub-plugin of a non-core parent (vrroomruntime:companion ->
# mod/vrroom/runtime/companion, from mod_vrroom's db/subplugins.json). Without
# one (an Exchange older than PLUGIN_DIR_), Moodle's core type map places it.
#
# KEEP_PATHS is what the sweep must leave alone. PLAN is the injection list,
# sorted by depth below: injecting a parent replaces its whole directory, so a
# sub-plugin written before its parent would be deleted by it.
KEEP_PATHS=""
PLAN=""
for SPEC in $PLUGIN_SPECS; do
  PLUGIN_TYPE="${SPEC%%:*}"
  PLUGIN_NAME="${SPEC#*:}"
  if [ -z "$PLUGIN_TYPE" ] || [ -z "$PLUGIN_NAME" ] || [ "$PLUGIN_TYPE" = "$SPEC" ]; then
    echo "ERROR: invalid plugin spec '$SPEC' in $PLUGIN_SPECS_VAR - expected type:name" >&2
    exit 1
  fi
  SUFFIX="${PLUGIN_TYPE}_${PLUGIN_NAME}_${BUNDLE_BRANCH}"
  DIRVAR="$(oer_varname "PLUGIN_DIR_${SUFFIX}")"
  ZIPVAR="$(oer_varname "PLUGIN_ZIP_${SUFFIX}")"
  SHAVAR="$(oer_varname "PLUGIN_SHA256_${SUFFIX}")"
  if [ -z "${!ZIPVAR:-}" ] || [ -z "${!SHAVAR:-}" ]; then
    echo "ERROR: $PLUGIN_SPECS_VAR names $SPEC but $ZIPVAR / $SHAVAR is missing from the config" >&2
    exit 1
  fi
  if ! [[ "${!SHAVAR}" =~ ^[0-9a-f]{64}$ ]]; then
    echo "ERROR: $SHAVAR is not a sha256 checksum: '${!SHAVAR}'" >&2
    exit 1
  fi
  PLUGIN_DIR="${!DIRVAR:-}"
  if [ -n "$PLUGIN_DIR" ]; then
    if ! oer_check_plugin_dir "$PLUGIN_DIR" "$PLUGIN_NAME"; then
      echo "ERROR: $DIRVAR for $SPEC is refused (see above) - fix the config" >&2
      exit 1
    fi
  else
    # Moodle's full core plugin-type-to-directory map, shared with
    # build-bundle-with-plugins.sh (scripts/common.sh).
    TYPE_DIR="$(oer_plugin_type_dir "$PLUGIN_TYPE")" || {
      echo "       ($SPEC has no $DIRVAR in the config; a sub-plugin of a non-core" >&2
      echo "       parent needs one - download the config again from a current Exchange)" >&2
      exit 1
    }
    PLUGIN_DIR="$TYPE_DIR/$PLUGIN_NAME"
  fi
  KEEP_PATHS="$KEEP_PATHS $PLUGIN_DIR"
  PLAN="$PLAN$PLUGIN_DIR"$'\t'"$PLUGIN_TYPE"$'\t'"$PLUGIN_NAME"$'\t'"${!SHAVAR}"$'\t'"${!ZIPVAR}"$'\n'
done
# $(...) strips the final newline: every reader below adds it back, or read
# would drop the deepest plugin (a last line without a newline ends the loop).
SORTED_PLAN="$(printf '%s' "$PLAN" | oer_sort_by_depth)"

# --- Site settings -------------------------------------------------------------
# Three sources, one set of install.sq3 rows:
#   SITE_SETTING_<name>=<value>  -> a core mdl_config row
#   SITE_FILTER_<name>=on|off    -> the filter's mdl_filter_active row at
#                                    system context (filter state goes
#                                    through filter_set_global_state(), not
#                                    set_config() — why the file spells the
#                                    two prefixes differently)
#   TRIAL_DEFAULT_LANG=<code>    -> the 'lang' config row (the trial's
#                                    default language)
#
# Field/line delimiters use real control characters (not literal backslash
# sequences fed through printf %b) so a value is never re-interpreted for
# escape sequences it happens to contain; a stray delimiter inside a value
# still fails closed (bake-settings.php aborts the whole batch on a
# malformed line) rather than silently misassigning a field.
FIELDSEP=$'\x1f'
SETTINGS_LINES=""
for name in "${!SITE_SETTING_@}"; do
  SETTINGS_LINES="${SETTINGS_LINES}SETTING${FIELDSEP}${name#SITE_SETTING_}${FIELDSEP}${!name}"$'\n'
done
for name in "${!SITE_FILTER_@}"; do
  SETTINGS_LINES="${SETTINGS_LINES}FILTER${FIELDSEP}${name#SITE_FILTER_}${FIELDSEP}${!name}"$'\n'
done
if [ -n "${TRIAL_DEFAULT_LANG:-}" ]; then
  SETTINGS_LINES="${SETTINGS_LINES}LANG${FIELDSEP}${TRIAL_DEFAULT_LANG}"$'\n'
fi

# --- What this bake depends on ----------------------------------------------------
# OER_BAKE_STOP_AFTER_INJECT=1 only writes the config's langpacks and plugins
# into the source tree and stops: no snapshot, no bundle, no recorded state.
# selftest.sh uses it, and it is a way to look at what a config injects.
if [ "${OER_BAKE_STOP_AFTER_INJECT:-0}" = "1" ]; then
  MODE="inject-only"
  REASON="OER_BAKE_STOP_AFTER_INJECT=1"
else
require_cmd "$PHP_BIN"
INPUTS_DIR="$TMPDL/inputs"
mkdir -p "$INPUTS_DIR"
{
  echo "moodle_commit=$(git -C "$MOODLE_DIR" rev-parse HEAD)"
  echo "git_ref=${GIT_REF:-}"
  echo "playground_commit=$(git -C "$PLAYGROUND_DIR" rev-parse HEAD)"
  # patch-playground.mjs's edits to tracked files (install.sh re-applies them
  # each run; npm's lockfile churn is not a build input).
  echo "playground_local_changes=$(git -C "$PLAYGROUND_DIR" diff HEAD -- . ':(exclude)package-lock.json' | sha256sum | cut -d' ' -f1)"
  echo "oer_scripts=$(cat "$SCRIPT_DIR/bake.sh" "$SCRIPT_DIR/common.sh" "$SCRIPT_DIR/bake-settings.php" \
    "$SCRIPT_DIR/oer-incremental-php.sh" "$SCRIPT_DIR/oer-check-snapshot.php" | sha256sum | cut -d' ' -f1)"
  echo "php=$("$PHP_BIN" -r 'echo PHP_VERSION;')"
  echo "langpacks=${LANGPACKS:-}"
  printf '%s' "$LANG_INPUTS"
  echo "settings=$(printf '%s' "$SETTINGS_LINES" | sort | sha256sum | cut -d' ' -f1)"
} >"$INPUTS_DIR/base-inputs.txt"
printf '%s' "$SORTED_PLAN" | awk -F'\t' 'NF { print $1, $2, $3, $4 }' | sort >"$INPUTS_DIR/plugins.txt"
FINGERPRINT="$(cat "$INPUTS_DIR/base-inputs.txt" "$INPUTS_DIR/plugins.txt" | sha256sum | cut -d' ' -f1)"

# Are the artifacts the last bake shipped still exactly what it left?
ASSETS_DIR="$PLAYGROUND_DIR/assets"
MANIFEST="$ASSETS_DIR/manifests/$BRANCH.json"
SHIPPED_SNAPSHOT="$ASSETS_DIR/moodle/$BRANCH/snapshot/install.sq3"
artifacts_intact() {
  local want
  [ -f "$STATE_DIR/shipped" ] && [ -f "$MANIFEST" ] && [ -f "$SHIPPED_SNAPSHOT" ] || return 1
  while read -r want path; do
    [ -f "$path" ] && [ "$(oer_sha256 "$path")" = "$want" ] || return 1
  done <"$STATE_DIR/shipped"
}
INTACT=0
artifacts_intact && INTACT=1

DECISION="$(oer_bake_decide "$STATE_DIR" "$INPUTS_DIR/base-inputs.txt" "$INPUTS_DIR/plugins.txt" "$INTACT")"
MODE="${DECISION%%$'\t'*}"
REASON="${DECISION#*$'\t'}"
fi

if [ "$MODE" = "skip" ]; then
  report "SKIPPED - $REASON (fingerprint ${FINGERPRINT:0:12})"
  exit 0
fi
echo "== $BRANCH: $MODE bake - $REASON ==" >&2

# --- Language packs: inject ------------------------------------------------------
# Drop packs an earlier run baked that this configuration no longer names. The
# source tree is a cache, and nothing else ever removes them (see common.sh's
# sweep comment).
# shellcheck disable=SC2086
oer_sweep_unconfigured_langpacks "$WEBROOT" ${LANGPACKS:-} >/dev/null
for code in ${LANGPACKS:-}; do
  LANGDIR="$TMPDL/lang-$code"
  mkdir -p "$LANGDIR"
  unzip -q "$DL_CACHE/langpacks/$BUNDLE_BRANCH/$code.zip" -d "$LANGDIR"
  TARGET="$WEBROOT/oer-baked-lang/$code"
  rm -rf "$TARGET"
  mkdir -p "$(dirname "$TARGET")"
  # The pack zip's top-level entry is normally "<code>/"; normalize so
  # oer-baked-lang/<code>/langconfig.php exists regardless of the zip's
  # exact internal layout.
  if [ -d "$LANGDIR/$code" ]; then
    mv "$LANGDIR/$code" "$TARGET"
  else
    mv "$LANGDIR" "$TARGET"
  fi
  if [ ! -f "$TARGET/langconfig.php" ]; then
    echo "ERROR: baked language pack '$code' has no langconfig.php at $TARGET" >&2
    exit 1
  fi
done

# --- Plugins: inject -------------------------------------------------------------
# Every configured plugin is written again on every bake that is not skipped,
# from the download cache (seconds, no network for an unchanged plugin). So the
# source tree matches the config exactly, whatever an earlier run or a person
# left in it. That is what makes reusing the last snapshot safe: its files are
# the files the snapshot was built from.
#
# The sweep keeps the wanted paths. An injected parent is one untracked
# directory to git, so the sub-plugins inside it (bundled in its own ZIP, or
# injected separately) are never candidates on their own: they stay with their
# parent, and a de-configured one is removed when the parent is re-injected.
# shellcheck disable=SC2086
oer_sweep_unconfigured_plugins "$MOODLE_DIR" "$WEBROOT" $KEEP_PATHS >/dev/null

# Read on fd 3, not stdin: the loop body runs curl and unzip, and unzip reads
# stdin when it wants to ask something.
while IFS=$'\t' read -r -u 3 PLUGIN_DIR PLUGIN_TYPE PLUGIN_NAME PLUGIN_SHA PLUGIN_URL; do
  [ -n "$PLUGIN_DIR" ] || continue
  echo "== Plugin $PLUGIN_TYPE:$PLUGIN_NAME ==" >&2
  PLUGIN_ZIP="$(oer_fetch_verified "$PLUGIN_URL" "$PLUGIN_SHA" "$DL_CACHE/plugins")"

  PLUGIN_SRC="$TMPDL/plugin-src-$PLUGIN_TYPE-$PLUGIN_NAME"
  rm -rf "$PLUGIN_SRC"
  mkdir -p "$PLUGIN_SRC"
  unzip -q "$PLUGIN_ZIP" -d "$PLUGIN_SRC"
  # allowlist_file.php mirrors the plugin's own repo zip, which typically
  # has a single top-level directory (moodle-mod_quizquest-main/ or
  # similar); descend into it if that's the only entry, so files land
  # directly under mod/quizquest/, not mod/quizquest/moodle-mod_quizquest-main/.
  ENTRY_COUNT=$(find "$PLUGIN_SRC" -mindepth 1 -maxdepth 1 | wc -l)
  if [ "$ENTRY_COUNT" -eq 1 ]; then
    INNER=$(find "$PLUGIN_SRC" -mindepth 1 -maxdepth 1 -type d)
    [ -n "$INNER" ] && PLUGIN_SRC="$INNER"
  fi

  # The package says what it is; the config says where we are about to put it.
  # If they disagree, Moodle's installer will abort the whole bundle build
  # several minutes later with "Plugin X is installed in incorrect location",
  # by which point the cause is far off screen. Catch it here instead, while
  # the offending spec is still on the operator's screen.
  #
  # The usual cause is an allowlist entry whose plugin name was typed by hand
  # before the Exchange derived it from the package: the old form asked for
  # the name "without type prefix" and accepted the full frankenstyle name, so
  # "local:local_accessibility" targets local/local_accessibility and Moodle
  # rejects it. Re-adding the plugin on a 1.0.5+ Exchange fixes the row at
  # source, since the name is read from version.php rather than typed.
  DECLARED_COMPONENT="$(oer_declared_component "$PLUGIN_SRC/version.php")"
  EXPECTED_COMPONENT="${PLUGIN_TYPE}_${PLUGIN_NAME}"
  if [ -n "$DECLARED_COMPONENT" ] && [ "$DECLARED_COMPONENT" != "$EXPECTED_COMPONENT" ]; then
    echo "ERROR: the config asks for '$PLUGIN_TYPE:$PLUGIN_NAME', which would install this" >&2
    echo "       plugin as '$EXPECTED_COMPONENT', but its version.php declares" >&2
    echo "       '$DECLARED_COMPONENT'. Moodle refuses a plugin in the wrong directory," >&2
    echo "       so the bundle build would fail later with 'detectedmisplacedplugin'." >&2
    case "$DECLARED_COMPONENT" in
      "${PLUGIN_TYPE}_${PLUGIN_TYPE}_"*|"${PLUGIN_TYPE}_"*)
        SUGGESTED="${DECLARED_COMPONENT#"${PLUGIN_TYPE}_"}"
        echo "       Expected spec: '$PLUGIN_TYPE:$SUGGESTED'." >&2
        ;;
    esac
    echo "       Fix the allowlist entry on the Exchange (re-add the plugin so its" >&2
    echo "       name is read from version.php), download the config again, re-run." >&2
    exit 1
  fi

  # Clear out anything an earlier run left in the wrong place before writing.
  # The Moodle source tree is a cache that survives between builds and the
  # injection below only replaces the directory it writes, so a plugin injected
  # under a wrong name once would otherwise stay there and fail every later build.
  TYPE_DIR="${PLUGIN_DIR%/*}"
  oer_sweep_misplaced_plugins "$WEBROOT/$TYPE_DIR" "$PLUGIN_TYPE"

  TARGET_DIR="$WEBROOT/$PLUGIN_DIR"
  echo "   -> $TARGET_DIR" >&2
  # shellcheck disable=SC2086
  mapfile -t NESTED < <(oer_nested_paths "$PLUGIN_DIR" $KEEP_PATHS)
  oer_inject_plugin "$PLUGIN_SRC" "$TARGET_DIR" "${NESTED[@]}"
done 3< <(printf '%s\n' "$SORTED_PLAN")

if [ "$MODE" = "inject-only" ]; then
  report "injected only ($REASON): plugins=[${PLUGIN_SPECS:-}] langpacks=[${LANGPACKS:-}]"
  exit 0
fi

# --- Install snapshot ---------------------------------------------------------------
# Same pre-snapshot pipeline as the playground's build-moodle-bundle.sh, so the
# SNAPSHOT_FINGERPRINT computed below is the one that script computes when this
# script runs it: the bundle build then finds this snapshot as a cache hit and
# only packs. The playground's own snapshot generation never runs for a baked
# branch; its fingerprint covers neither plugins nor settings, so it could not
# tell a stale snapshot from a current one.
"$PLAYGROUND_DIR/scripts/patch-moodle-source.sh" "$MOODLE_DIR" "$BRANCH"

if [ -f "$MOODLE_DIR/composer.json" ] && [ -f "$WEBROOT/version.php" ] \
  && { [ ! -f "$MOODLE_DIR/vendor/autoload.php" ] || [ "$MOODLE_DIR/composer.lock" -nt "$MOODLE_DIR/vendor/autoload.php" ]; }; then
  require_cmd composer
  echo "Installing Composer runtime dependencies (Moodle 5.1+)" >&2
  (cd "$MOODLE_DIR" && composer install --no-dev --prefer-dist --classmap-authoritative --no-interaction --no-progress)
fi

COMPONENT_CACHE_DIR="$MOODLE_DIR/.playground"
mkdir -p "$COMPONENT_CACHE_DIR"
"$PHP_BIN" "$PLAYGROUND_DIR/scripts/generate-component-cache.php" "$MOODLE_DIR" "$COMPONENT_CACHE_DIR/core_component.php" "/www/moodle"

SNAPSHOT_OUT="$TMPDL/snapshot"
# shellcheck disable=SC2086
check_snapshot() {
  echo "== Checking the snapshot against the source tree ==" >&2
  "$PHP_BIN" "$SCRIPT_DIR/oer-check-snapshot.php" "$SNAPSHOT_OUT/install.sq3" "$WEBROOT" $KEEP_PATHS >"$TMPDL/check.log" 2>&1
  local rc=$?
  sed 's/^/   /' "$TMPDL/check.log" >&2
  return $rc
}
apply_settings() {
  if [ -n "$SETTINGS_LINES" ]; then
    echo "== Applying settings to the snapshot ==" >&2
    printf '%s' "$SETTINGS_LINES" | "$PHP_BIN" "$SCRIPT_DIR/bake-settings.php" "$SNAPSHOT_OUT/install.sq3"
  fi
}
full_snapshot() {
  rm -rf "$SNAPSHOT_OUT"
  mkdir -p "$SNAPSHOT_OUT"
  PHP_BIN="$PHP_BIN" "$PLAYGROUND_DIR/scripts/generate-install-snapshot.sh" "$MOODLE_DIR" "$SNAPSHOT_OUT"
  apply_settings
}

T_SNAP=$(date +%s)
case "$MODE" in
  repack)
    rm -rf "$SNAPSHOT_OUT"
    mkdir -p "$SNAPSHOT_OUT"
    cp "$STATE_DIR/install.sq3" "$STATE_DIR/localcache.zip" "$SNAPSHOT_OUT/"
    if ! check_snapshot; then
      MODE="full"
      REASON="$REASON; the saved snapshot failed the check, so rebuilt"
      full_snapshot
      check_snapshot || { echo "ERROR: the freshly built snapshot disagrees with the source tree (above)" >&2; exit 1; }
    fi
    ;;
  incremental)
    rm -rf "$SNAPSHOT_OUT"
    mkdir -p "$SNAPSHOT_OUT"
    if OER_REAL_PHP="$PHP_BIN" OER_SEED_DB="$STATE_DIR/install.sq3" PHP_BIN="$SCRIPT_DIR/oer-incremental-php.sh" \
        "$PLAYGROUND_DIR/scripts/generate-install-snapshot.sh" "$MOODLE_DIR" "$SNAPSHOT_OUT" \
      && apply_settings && check_snapshot; then
      :
    else
      echo "== Incremental upgrade of the snapshot failed (above): falling back to a full build ==" >&2
      MODE="full"
      REASON="$REASON; the incremental upgrade failed, so rebuilt from scratch"
      full_snapshot
      check_snapshot || { echo "ERROR: the freshly built snapshot disagrees with the source tree (above)" >&2; exit 1; }
    fi
    ;;
  full)
    full_snapshot
    check_snapshot || { echo "ERROR: the freshly built snapshot disagrees with the source tree (above)" >&2; exit 1; }
    ;;
esac
SNAP_SECONDS=$(( $(date +%s) - T_SNAP ))

# Compute the fingerprint EXACTLY as build-moodle-bundle.sh does (its
# snapshot-caching section), so the bundle build below finds THIS snapshot as a
# cache hit. This is a literal copy of that algorithm: there is no function to
# import from a shell script. If upstream ever changes it, the shipped-snapshot
# check after the build fails loudly instead of shipping the wrong one.
MOODLE_COMMIT=$(git -C "$MOODLE_DIR" rev-parse HEAD 2>/dev/null || echo "unknown")
SCRIPTS_HASH=$(cat \
  "$PLAYGROUND_DIR/scripts/generate-install-snapshot.sh" \
  "$PLAYGROUND_DIR/scripts/patch-moodle-source.sh" \
  "$PLAYGROUND_DIR/scripts/generate-component-cache.php" \
  2>/dev/null | shasum -a 256 | cut -d' ' -f1)
PATCHES_HASH=$(find "$PLAYGROUND_DIR/patches" -type f 2>/dev/null | sort | xargs cat 2>/dev/null | shasum -a 256 | cut -d' ' -f1)
SNAPSHOT_FINGERPRINT="${MOODLE_COMMIT}-$(printf '%.16s' "$SCRIPTS_HASH")-$(printf '%.16s' "$PATCHES_HASH")"

SNAPSHOT_CACHE_DIR="$PLAYGROUND_DIR/.cache/snapshots"
rm -rf "${SNAPSHOT_CACHE_DIR:?}/$BRANCH"
mkdir -p "$SNAPSHOT_CACHE_DIR/$BRANCH/$SNAPSHOT_FINGERPRINT"
cp "$SNAPSHOT_OUT/install.sq3" "$SNAPSHOT_OUT/localcache.zip" "$SNAPSHOT_CACHE_DIR/$BRANCH/$SNAPSHOT_FINGERPRINT/"

# --- Bundle ----------------------------------------------------------------------------
echo "== Building the $BRANCH bundle ==" >&2
T_PACK=$(date +%s)
(cd "$PLAYGROUND_DIR" && env BRANCH="$BRANCH" PHP_BIN="$PHP_BIN" ${GIT_REF:+GIT_REF="$GIT_REF"} npm run bundle)
PACK_SECONDS=$(( $(date +%s) - T_PACK ))

# The bundle must carry exactly the snapshot checked above. It would not if the
# build fetched a different commit or its cache fingerprint drifted from the
# copy above, and it would then have generated a snapshot of its own.
if [ "$(oer_sha256 "$SHIPPED_SNAPSHOT")" != "$(oer_sha256 "$SNAPSHOT_OUT/install.sq3")" ]; then
  echo "ERROR: the built $BRANCH bundle does not carry the baked snapshot. The bundle" >&2
  echo "       build did not take it from the cache (a different Moodle commit, or" >&2
  echo "       playground's snapshot fingerprint changed). Nothing is recorded; re-run." >&2
  exit 1
fi
BUNDLE_FILE="$(sed -n 's/^[[:space:]]*"fileName":[[:space:]]*"\(moodle-core-[^"]*\.tar\.zst\)".*/\1/p' "$MANIFEST" | head -n 1)"
BUNDLE_PATH="$ASSETS_DIR/moodle/$BRANCH/$BUNDLE_FILE"
if [ -z "$BUNDLE_FILE" ] || [ ! -f "$BUNDLE_PATH" ]; then
  echo "ERROR: $MANIFEST names no bundle file that exists ($BUNDLE_FILE)" >&2
  exit 1
fi

# --- Record what was shipped ----------------------------------------------------------
NEWSTATE="$STATE_DIR.new"
rm -rf "$NEWSTATE"
mkdir -p "$NEWSTATE"
cp "$INPUTS_DIR/base-inputs.txt" "$INPUTS_DIR/plugins.txt" "$NEWSTATE/"
echo "$FINGERPRINT" >"$NEWSTATE/fingerprint"
cp "$SNAPSHOT_OUT/install.sq3" "$SNAPSHOT_OUT/localcache.zip" "$NEWSTATE/"
{
  for f in "$MANIFEST" "$BUNDLE_PATH" "$SHIPPED_SNAPSHOT" "$ASSETS_DIR/moodle/$BRANCH/snapshot/localcache.zip"; do
    echo "$(oer_sha256 "$f") $f"
  done
} >"$NEWSTATE/shipped"
rm -rf "$STATE_DIR"
mv "$NEWSTATE" "$STATE_DIR"

# Published next to the bundle (deploy.sh copies assets/), so what a deployed
# bundle was built from can be read off the server.
mkdir -p "$ASSETS_DIR/oer-bake"
"$PHP_BIN" -r '
  [$_, $branch, $ref, $fp, $mode, $reason, $inputs, $plugins] = $argv;
  $base = [];
  foreach (file($inputs, FILE_IGNORE_NEW_LINES | FILE_SKIP_EMPTY_LINES) as $l) {
      [$k, $v] = array_pad(explode("=", $l, 2), 2, "");
      $base[$k] = $v;
  }
  $list = [];
  foreach (file($plugins, FILE_IGNORE_NEW_LINES | FILE_SKIP_EMPTY_LINES) as $l) {
      [$dir, $type, $name, $sha] = explode(" ", $l);
      $list[] = ["component" => $type . "_" . $name, "dir" => $dir, "sha256" => $sha];
  }
  echo json_encode(["branch" => $branch, "gitRef" => $ref, "moodleCommit" => $base["moodle_commit"] ?? "",
      "fingerprint" => $fp, "mode" => $mode, "reason" => $reason, "builtAt" => gmdate("c"),
      "plugins" => $list, "langpacks" => $base["langpacks"] ?? ""], JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES), "\n";
' "$BRANCH" "${GIT_REF:-}" "$FINGERPRINT" "$MODE" "$REASON" "$INPUTS_DIR/base-inputs.txt" "$INPUTS_DIR/plugins.txt" \
  >"$ASSETS_DIR/oer-bake/$BRANCH.json"

case "$MODE" in
  full) WHAT="FULL REBUILD" ;;
  incremental) WHAT="INCREMENTAL" ;;
  repack) WHAT="REPACKED" ;;
esac
report "$WHAT - $REASON (snapshot ${SNAP_SECONDS}s, pack ${PACK_SECONDS}s, fingerprint ${FINGERPRINT:0:12})"
