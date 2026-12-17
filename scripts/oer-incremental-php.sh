#!/bin/bash
# A PHP_BIN stand-in that turns the playground's generate-install-snapshot.sh
# into an incremental build. bake.sh uses it only when the sole change since
# the last bake of a branch is plugins added or updated.
#
# Every PHP call passes straight through to the real PHP ($OER_REAL_PHP), except
# the one that runs admin/cli/install_database.php. That call instead copies the
# last bake's finished snapshot ($OER_SEED_DB) into the database file the
# snapshot script's config.php names, then runs Moodle's own
# admin/cli/upgrade.php against it. Moodle installs the new plugins and upgrades
# the updated ones, and leaves everything else as it was.
#
# Everything generate-install-snapshot.sh does after the install still runs
# unchanged on the upgraded database, in a fresh moodledata:
#   - the post-install defaults (only ones still unset) and
#     admin_apply_default_settings() for the new plugins' settings;
#   - the version hashes the runtime compares on boot;
#   - the ad-hoc task drain, which rebuilds every theme's CSS: upgrade.php's own
#     upgrade_themes() queues build_installed_themes_task;
#   - the DI container and the RequireJS combine (now including the new
#     plugins' AMD modules);
#   - the localcache.zip packing.
# So the seed it ships is regenerated from scratch, not reused. The only thing
# carried over is the database.
set -euo pipefail

REAL_PHP="${OER_REAL_PHP:?OER_REAL_PHP must name the real PHP CLI}"
SEED_DB="${OER_SEED_DB:?OER_SEED_DB must name the snapshot to upgrade}"

installer=""
for arg in "$@"; do
  case "$arg" in
    */admin/cli/install_database.php) installer="$arg" ;;
  esac
done
if [ -z "$installer" ]; then
  exec "$REAL_PHP" "$@"
fi

source_dir="${installer%/admin/cli/install_database.php}"
dbfile="$(sed -n "s/^[[:space:]]*'file' => '\(.*\)',[[:space:]]*\$/\1/p" "$source_dir/config.php" | head -n 1)"
if [ -z "$dbfile" ]; then
  echo "ERROR: oer-incremental-php: cannot find the database file in $source_dir/config.php" >&2
  exit 1
fi

echo "OER incremental: upgrading the previous snapshot ($SEED_DB) instead of installing from scratch"
cp "$SEED_DB" "$dbfile"
exec "$REAL_PHP" -d max_input_vars=5000 "$source_dir/admin/cli/upgrade.php" --non-interactive --allow-unstable
