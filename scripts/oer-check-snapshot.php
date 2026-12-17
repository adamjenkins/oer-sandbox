<?php
// This file is part of the oer-sandbox build scripts.
//
// Refuses an install snapshot whose database disagrees with the Moodle source
// tree it will ship with. Every plugin bake.sh placed, and every sub-plugin
// inside it, must be registered in mdl_config_plugins at exactly the version its
// version.php declares. Moodle core's version must match public/version.php.
//
// Usage: php oer-check-snapshot.php <install.sq3> <webroot> [<webroot-relative plugin dir>...]
// Prints one line per component checked. Exits 1 on any mismatch.
//
// This is the guard that makes an incremental bake safe to ship. A seed
// snapshot that does not match its inputs, or an upgrade that skipped a plugin,
// fails here instead of reaching a trial. Full bakes run it too.
//
// @copyright  2026 Adam Jenkins <adam@wisecat.net>
// @license    http://www.gnu.org/copyleft/gpl.html GNU GPL v3 or later

if ($argc < 3) {
    fwrite(STDERR, "Usage: php oer-check-snapshot.php <install.sq3> <webroot> [plugin dirs...]\n");
    exit(2);
}
[, $dbfile, $webroot] = $argv;
$dirs = array_slice($argv, 3);

/**
 * Reads one integer assignment from a version.php without executing it.
 *
 * @param string $file version.php path
 * @param string $lhs  the assigned expression, e.g. '$plugin->version'
 * @return string|null the digits, or null when not found
 */
function oer_read_version(string $file, string $lhs): ?string {
    $src = @file_get_contents($file);
    if ($src === false) {
        return null;
    }
    $re = '/^\s*' . preg_quote($lhs, '/') . '\s*=\s*([0-9]+(?:\.[0-9]+)?)\s*;/m';
    return preg_match($re, $src, $m) ? $m[1] : null;
}

/**
 * Compares two version numbers as numbers: Moodle stores core's version
 * 2026100502.00 as '2026100502' (and a plugin's as an integer string).
 *
 * @param mixed $db value from the database (false when absent)
 * @param string|null $file value from version.php
 * @return bool
 */
function oer_same_version($db, ?string $file): bool {
    if ($db === false || $db === null || $file === null || !is_numeric((string) $db)) {
        return false;
    }
    return (float) $db === (float) $file;
}

/**
 * Reads the component a version.php declares.
 *
 * @param string $file version.php path
 * @return string|null
 */
function oer_read_component(string $file): ?string {
    $src = @file_get_contents($file);
    if ($src === false) {
        return null;
    }
    return preg_match('/^\s*\$plugin->component\s*=\s*[\'"]([a-z][a-z0-9_]*)[\'"]/m', $src, $m) ? $m[1] : null;
}

$db = new PDO('sqlite:' . $dbfile);
$db->setAttribute(PDO::ATTR_ERRMODE, PDO::ERRMODE_EXCEPTION);
$pluginversion = $db->prepare("SELECT value FROM mdl_config_plugins WHERE plugin = ? AND name = 'version'");
$coreversion = $db->query("SELECT value FROM mdl_config WHERE name = 'version'")->fetchColumn();

$failed = false;
$expectedcore = oer_read_version($webroot . '/version.php', '$version');
if (!oer_same_version($coreversion, $expectedcore)) {
    echo "MISMATCH core: database " . var_export($coreversion, true) . ", version.php " . var_export($expectedcore, true) . "\n";
    $failed = true;
} else {
    echo "ok core $coreversion\n";
}

// Each configured plugin dir, plus every sub-plugin its db/subplugins.json
// places under a type directory (bundled ones like mod_vrroom's runtime/builtin,
// and separately injected ones, which are also checked as configured dirs).
$checks = [];
foreach ($dirs as $dir) {
    $full = $webroot . '/' . $dir;
    $checks[$full] = true;
    $json = $full . '/db/subplugins.json';
    if (!is_readable($json)) {
        continue;
    }
    $types = json_decode((string) file_get_contents($json), true)['plugintypes'] ?? [];
    foreach ((array) $types as $typedir) {
        foreach (glob($webroot . '/' . $typedir . '/*/version.php') ?: [] as $sub) {
            $checks[dirname($sub)] = true;
        }
    }
}

foreach (array_keys($checks) as $full) {
    $file = $full . '/version.php';
    $component = oer_read_component($file);
    $expected = oer_read_version($file, '$plugin->version');
    if ($component === null || $expected === null) {
        echo "MISMATCH $full: version.php declares no component/version\n";
        $failed = true;
        continue;
    }
    $pluginversion->execute([$component]);
    $actual = $pluginversion->fetchColumn();
    if (!oer_same_version($actual, $expected)) {
        echo "MISMATCH $component: database " . var_export($actual, true) . ", version.php $expected\n";
        $failed = true;
    } else {
        echo "ok $component $actual\n";
    }
}

exit($failed ? 1 : 0);
