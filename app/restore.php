<?php

/**
 * Fast Database Restore — companion page to Adminer
 *
 * Receives an uploaded SQL dump (.sql, .sql.gz, or .sql.zst), then shells out
 * to the native CLI:
 *
 *   MySQL/MariaDB   decompressor | mysql --defaults-extra-file=…
 *   PostgreSQL      decompressor | psql --single-transaction -v ON_ERROR_STOP=1
 *
 * Pairs with the `dump-mysqldump.php` / `dump-pgdump.php` Adminer plugins:
 * those produce the .sql.zst, this one ingests it. End-to-end the path stays
 * in C-land (mysqldump / pg_dump / zstd / mysql / psql), bypassing Adminer's
 * row-by-row PHP iteration for ~order-of-magnitude speedup vs the built-in
 * Adminer import.
 *
 * Workflow guarantee — "upload first, then restore":
 *   PHP's multipart handler buffers the entire POST body to `upload_tmp_dir`
 *   BEFORE this script is invoked. By the time the script runs, the upload
 *   is complete on disk (regardless of how slow the client side was), so a
 *   subsequent client-network drop can't kill the import. We then move the
 *   tmp file to a stable path and stream it into mysql.
 *
 * Auth — relies on the user having an active Adminer session. Sessions are
 *   the same PHP session as Adminer because we session_start() the same way
 *   and the FastCGI script lives in the same PHP-FPM pool. The target of a
 *   restore has to be a server + username pair that Adminer has logged in to
 *   (AdminerFastRestoreLink::login() records it in the session only after the
 *   connection succeeded; a login that was merely posted does not count) and the
 *   posted password has to be the one that login used. The POST must carry
 *   Adminer's CSRF token. No login → bounce to Adminer's login page; failed
 *   attempts are throttled per client address.
 *
 * Client hardening — anyone can point Adminer at a database server they run, so
 *   the real boundary is that the clients can't be turned against the container,
 *   whatever the target and the dump say:
 *   - no user-supplied value is ever a bare argument: mysql gets one
 *     --option=value token per value, psql gets PG* environment variables, and
 *     both run with a fixed minimal environment and a private HOME;
 *   - mysql runs with --sandbox (no \!, system, source, tee) and
 *     --local-infile=0, and EDITOR/VISUAL point at /bin/false because the
 *     sandbox still allows \e;
 *   - psql runs with -X and gets the stream wrapped in \restrict / \unrestrict
 *     with a random key;
 *   - the password file and the dump live in a private 0700 directory that is
 *     removed on every exit, including a client that went away.
 *
 * Routed at /restore.php next to Adminer's index.php (nginx: `location ~ \.php$`;
 *   standalone: php -S), or under whatever prefix Adminer is served from.
 *
 * @author Vasilii Dementev
 * @license https://www.apache.org/licenses/LICENSE-2.0
 */

declare(strict_types=1);

// Adminer's session uses the `adminer_sid` cookie, set on the path of the URL
// Adminer is served from (`/` here; behind a prefix, X-Forwarded-Prefix + `/`).
// To read Adminer's $_SESSION we have to use the same name and a cookie path
// that does not shadow it BEFORE session_start().
$cookiePath = (string)preg_replace('~\?.*~', '', (string)($_SERVER['REQUEST_URI'] ?? '/'));
if (preg_match('~^/[-\w.]~', (string)($_SERVER['HTTP_X_FORWARDED_PREFIX'] ?? ''))) {
    $cookiePath = $_SERVER['HTTP_X_FORWARDED_PREFIX'] . $cookiePath;
}
$cookiePath = strtr(substr($cookiePath, 0, (int)strrpos($cookiePath, '/') + 1), [';' => '%3B', ',' => '%2C']);
session_name('adminer_sid');
session_set_cookie_params([
    'path'     => $cookiePath,
    'secure'   => (!empty($_SERVER['HTTPS']) && strcasecmp((string)$_SERVER['HTTPS'], 'off') !== 0)
        || filter_var(ini_get('session.cookie_secure'), FILTER_VALIDATE_BOOLEAN),
    'httponly' => true,
    'samesite' => 'Lax',
]);

/**
 * Is there a login that Adminer verified in this session (recorded by
 * AdminerFastRestoreLink::login() after a successful connection) and still holds?
 * $_SESSION['pwds'][driver][server][username] is an array while the login is
 * live (null after a logout or a failed login); $verified[driver][server][username]
 * is the HMAC of the password that connected.
 *
 * @param string[]|null $servers accepted spellings of the server, null = any
 * @param string|null   $mac     HMAC of the posted password, null = any
 */
function hasLogin(array $pwds, array $verified, string $driver, ?array $servers = null, ?string $user = null, ?string $mac = null): bool
{
    foreach ((array)($verified[$driver] ?? []) as $server => $users) {
        if ($servers !== null && !in_array((string)$server, $servers, true)) {
            continue;
        }
        foreach ((array)$users as $name => $stored) {
            if ($user !== null && (string)$name !== $user) {
                continue;
            }
            if (!is_string($stored) || !is_array($pwds[$driver][$server][$name] ?? null)) {
                continue;
            }
            if ($mac === null || hash_equals($stored, $mac)) {
                return true;
            }
        }
    }
    return false;
}

/**
 * Failed-login throttle: 10 failures per client address within 30 minutes block
 * further restores. Adminer's own lockout lives in adminer.php, which this page
 * does not load, so this is a small counter of the same shape in /tmp.
 *
 * @return bool true when the address is blocked (after counting a failure if asked)
 */
function throttled(string $ip, bool $fail = false): bool
{
    $fh = fopen('/tmp/adminer-restore-throttle', 'c+');
    if ($fh === false || !flock($fh, LOCK_EX)) {
        return true;
    }
    $now = time();
    $all = json_decode((string)stream_get_contents($fh), true);
    $all = is_array($all) ? array_filter($all, static fn($e) => is_array($e) && ($e[0] ?? 0) >= $now) : [];
    $key = hash('sha256', $ip);
    if ($fail) {
        $all[$key] = [$all[$key][0] ?? $now + 1800, ($all[$key][1] ?? 0) + 1];
        ftruncate($fh, 0);
        rewind($fh);
        fwrite($fh, (string)json_encode($all));
    }
    flock($fh, LOCK_UN);
    fclose($fh);
    return ($all[$key][1] ?? 0) >= 10;
}

/** Remove the private work directory (files only, one level). */
function removeWorkDir(string $dir): void
{
    foreach ((array)scandir($dir) as $f) {
        if ($f !== '.' && $f !== '..') {
            @unlink("$dir/$f");
        }
    }
    @rmdir($dir);
}

// Adminer's own CSRF token: the random half XORed with the session's token,
// so verify_token() in Adminer accepts what this page issues and vice versa.
function csrfToken(string $sessionToken): string
{
    $rand = substr(bin2hex(random_bytes(strlen($sessionToken))), 0, strlen($sessionToken));
    return bin2hex($rand ^ $sessionToken) . ':' . $rand;
}

function csrfValid(string $sessionToken, string $posted): bool
{
    $parts = explode(':', $posted, 2);
    if (count($parts) !== 2 || strlen($parts[1]) !== strlen($sessionToken)) {
        return false;
    }
    return hash_equals(bin2hex($parts[1] ^ $sessionToken), $parts[0])
        && in_array($_SERVER['HTTP_SEC_FETCH_SITE'] ?? '', ['', 'same-origin'], true);
}

// Auth gate: an authenticated Adminer session, not just a cookie. The cookie
// is attacker-chosen, and $_SESSION['pwds'] is filled when a login is POSTed,
// before Adminer has tried it; only $_SESSION['restore_logins'] says a
// connection succeeded.
if (empty($_COOKIE['adminer_sid'])) {
    header('Location: ./');
    exit;
}
session_start();
$sessionToken = $_SESSION['token'] ?? null;
$pwds = (array)($_SESSION['pwds'] ?? []);
$verified = (array)($_SESSION['restore_logins'] ?? []);
$loginKey = $_SESSION['restore_key'] ?? null;
if (!is_string($sessionToken) || $sessionToken === '' || !is_string($loginKey) || $loginKey === ''
    || !(hasLogin($pwds, $verified, 'server') || hasLogin($pwds, $verified, 'pgsql'))) {
    session_abort();
    header('Location: ./');
    exit;
}
$formToken = csrfToken($sessionToken);
// Do not hold the session lock for the length of a restore: other Adminer
// tabs would hang until it is done.
session_write_close();

function h(string $s): string
{
    return htmlspecialchars($s, ENT_QUOTES, 'UTF-8');
}

function fmtBytes(int $n): string
{
    if ($n < 1024) return $n . ' B';
    if ($n < 1024 * 1024) return number_format($n / 1024, 1) . ' KiB';
    if ($n < 1024 * 1024 * 1024) return number_format($n / 1024 / 1024, 1) . ' MiB';
    return number_format($n / 1024 / 1024 / 1024, 2) . ' GiB';
}

$msg = '';
$ok  = false;

// Which client to pipe into. The Fast Restore link passes ?engine= from the
// driver of the current Adminer connection; the form can override it.
$engine = (($_POST['engine'] ?? $_GET['engine'] ?? '') === 'pgsql') ? 'pgsql' : 'mysql';
$engineName  = ($engine === 'pgsql' ? 'PostgreSQL' : 'MySQL');
$clientName  = ($engine === 'pgsql' ? 'psql' : 'mysql');
$defaultPort = ($engine === 'pgsql' ? 5432 : 3306);

if ($_SERVER['REQUEST_METHOD'] === 'POST' && !csrfValid($sessionToken, (string)($_POST['token'] ?? ''))) {
    $msg = 'Invalid CSRF token. Reload this page and submit the form again.';
} elseif ($_SERVER['REQUEST_METHOD'] === 'POST' && !empty($_FILES['dump']['tmp_name'])) {
    $host = trim((string)($_POST['host']     ?? ''));
    $port = (int)         ($_POST['port']     ?? $defaultPort);
    $user = trim((string)($_POST['user']     ?? ''));
    $pass =      (string)($_POST['password'] ?? '');
    $db   = trim((string)($_POST['db']       ?? ''));

    // Adminer names a server `host`, or `host:port` for a non-default port.
    $servers = ["$host:$port"];
    if ($port === $defaultPort) {
        $servers[] = $host;
    }

    if ($host === '' || $user === '' || $db === '') {
        $msg = 'Host, user, and database are required.';
    } elseif (preg_match('~[\x00-\x1f\x7f]~', $host . $user . $db . $pass)) {
        $msg = 'Control characters are not allowed in the target.';
    } elseif ($host[0] === '-' || $user[0] === '-' || $db[0] === '-') {
        $msg = 'Host, user, and database must not start with a dash.';
    } elseif ($port < 1 || $port > 65535) {
        $msg = 'Port must be between 1 and 65535.';
    } elseif (throttled((string)($_SERVER['REMOTE_ADDR'] ?? ''))) {
        http_response_code(429);
        header('Retry-After: 1800');
        $msg = 'Too many failed attempts. Try again in 30 minutes.';
    } elseif (!hasLogin($pwds, $verified, $engine === 'pgsql' ? 'pgsql' : 'server', $servers, $user, hash_hmac('sha256', $pass, $loginKey))) {
        throttled((string)($_SERVER['REMOTE_ADDR'] ?? ''), true);
        $msg = "No Adminer login for $user on $host:$port with this password in this session. Log in to that server in Adminer first.";
    } elseif ($_FILES['dump']['error'] !== UPLOAD_ERR_OK) {
        $msg = sprintf('Upload error (code %d).', $_FILES['dump']['error']);
    } else {
        // ---- Private work directory ----------------------------------------
        // The password file and the staged dump live in a 0700 directory that
        // goes away on every exit: a normal end, a fatal error, a client that
        // disconnected (ignore_user_abort keeps the script running to the
        // cleanup), a failed client.
        ignore_user_abort(true);
        $work = '/tmp/restore-' . bin2hex(random_bytes(8));
        if (!mkdir($work, 0700)) {
            $work = '';
        } else {
            register_shutdown_function(static function () use ($work) {
                removeWorkDir($work);
            });
        }
        // ---- Stage the upload to a path the clients can read ---------------
        $staged = "$work/dump";
        if ($work === '' || !move_uploaded_file($_FILES['dump']['tmp_name'], $staged)) {
            $msg = 'Could not stage upload (move_uploaded_file failed).';
        } else {
            chmod($staged, 0600);
            $stagedSize = (int)filesize($staged);

            // ---- Detect compression by magic bytes ----------------------
            $fh = fopen($staged, 'rb');
            $magic = (string)fread($fh, 4);
            fclose($fh);

            if (strncmp($magic, "\x28\xb5\x2f\xfd", 4) === 0) {
                $decomp = '/usr/bin/zstd -dc';
                $fmt    = 'zstd';
            } elseif (strncmp($magic, "\x1f\x8b", 2) === 0) {
                $decomp = '/usr/bin/gunzip -c';
                $fmt    = 'gzip';
            } else {
                $decomp = '/bin/cat';
                $fmt    = 'plain SQL';
            }

            // ---- Environment and credentials, kept out of argv ----------
            // A fixed environment: nothing inherited from php-fpm, a private
            // HOME (no ~/.psqlrc, ~/.my.cnf, ~/.postgresql), EDITOR/VISUAL that
            // do nothing (mysql's --sandbox still allows \e). mysql reads the
            // password from a 0600 defaults file, psql from PGPASSWORD; either
            // way `/proc/<pid>/cmdline` stays clean. proc_open() replaces the
            // environment wholesale, so PATH is spelled out for the shell.
            $env = [
                'PATH'   => '/usr/local/bin:/usr/bin:/bin',
                'LANG'   => 'C.UTF-8',
                'HOME'   => $work,
                'TMPDIR' => $work,
                'EDITOR' => '/bin/false',
                'VISUAL' => '/bin/false',
            ];
            $cnf = "$work/client.cnf";
            if ($engine === 'mysql') {
                $fh = fopen($cnf, 'x');
                chmod($cnf, 0600);
                fwrite($fh, sprintf("[client]\npassword = %s\n", '"' . addcslashes($pass, "\\\"") . '"'));
                fclose($fh);
            } else {
                $env += [
                    'PGHOST'            => $host,
                    'PGPORT'            => (string)$port,
                    'PGUSER'            => $user,
                    'PGDATABASE'        => $db,
                    'PGPASSWORD'        => $pass,
                    'PGCONNECT_TIMEOUT' => '30',
                ];
            }

            // ---- Build & run pipeline -----------------------------------
            if ($engine === 'mysql') {
                // Every user-supplied value is a single --option=value token, so
                // none of them can be read as another option. --defaults-extra-file
                // has to stay the first option; --local-infile=0 (a server can ask
                // the client for any local file) and --sandbox (the dump is
                // untrusted: no \!, system, source, tee) come last so nothing
                // before them can switch them off.
                $cmd = sprintf(
                    '%s < %s | /usr/bin/mysql --defaults-extra-file=%s %s %s %s %s --ssl-verify-server-cert=0 --default-character-set=utf8mb4 --local-infile=0 --sandbox 2>&1',
                    $decomp,
                    escapeshellarg($staged),
                    escapeshellarg($cnf),
                    escapeshellarg('--host=' . $host),
                    escapeshellarg('--port=' . $port),
                    escapeshellarg('--user=' . $user),
                    escapeshellarg('--database=' . $db)
                );
            } else {
                // ON_ERROR_STOP + single transaction: a failed restore rolls
                // back instead of leaving the database half-written, and the
                // exit code actually reflects it.
                //
                // The connection parameters are PG* variables, never a
                // --dbname argument, which libpq would parse as a connection
                // string (host=..., sslkeylogfile=...); PGDATABASE is taken
                // literally. -X skips any psqlrc.
                //
                // The dump is untrusted, so psql runs it in restricted mode:
                // `\restrict <random key>` first, `\unrestrict` last, and every
                // other backslash command (\!, \copy, \o, ...) is refused.
                // pg_dump 17.6+ writes its own \restrict line near the top and
                // \unrestrict as the last statement; those would fail inside
                // restricted mode (and \unrestrict with the dump's key is the way
                // out), so sed drops exactly those two lines.
                $key = bin2hex(random_bytes(16));
                $cmd = sprintf(
                    "{ printf '%%s\\n' %s; %s < %s | sed -e %s -e %s -e %s -e %s; printf '\\n%%s\\n' %s; }"
                    . ' | /usr/bin/psql -X --no-password --quiet --single-transaction -v ON_ERROR_STOP=1',
                    escapeshellarg('\\restrict ' . $key),
                    $decomp,
                    escapeshellarg($staged),
                    escapeshellarg('1,20{/^\\\\restrict [[:alnum:]]*$/d}'),
                    escapeshellarg('$!N'),
                    escapeshellarg('${/^\\\\unrestrict [[:alnum:]]*\\n\\{0,1\\}$/d}'),
                    escapeshellarg('P;D'),
                    escapeshellarg('\\unrestrict ' . $key)
                );
            }

            $startedAt = microtime(true);

            $proc = proc_open(
                $cmd,
                [
                    0 => ['pipe', 'r'],
                    1 => ['pipe', 'w'],
                    2 => ['pipe', 'w'],
                ],
                $pipes,
                null,
                $env
            );

            if (!is_resource($proc)) {
                $msg = 'proc_open failed — could not start restore pipeline.';
            } else {
                fclose($pipes[0]);
                $stdout = (string)stream_get_contents($pipes[1]);
                $stderr = (string)stream_get_contents($pipes[2]);
                fclose($pipes[1]);
                fclose($pipes[2]);
                $rc = proc_close($proc);

                $elapsed = microtime(true) - $startedAt;

                if ($rc === 0) {
                    $ok  = true;
                    $msg = sprintf(
                        "Restore completed in %.2f s.\n"
                        . "  file:   %s (%s, %s)\n"
                        . "  target: %s on %s:%d as %s ($engineName)\n",
                        $elapsed,
                        $_FILES['dump']['name'],
                        fmtBytes($stagedSize),
                        $fmt,
                        $db, $host, $port, $user
                    );
                    if (trim($stdout) !== '') {
                        $msg .= "\n--- $clientName stdout ---\n" . $stdout;
                    }
                    if (trim($stderr) !== '') {
                        $msg .= "\n--- $clientName stderr (warnings) ---\n" . $stderr;
                    }
                } else {
                    $msg = sprintf(
                        "Restore FAILED (exit code %d, %.2f s).\n"
                        . "  file: %s (%s, %s)\n\n"
                        . "--- $clientName stdout ---\n%s\n--- $clientName stderr ---\n%s",
                        $rc, $elapsed,
                        $_FILES['dump']['name'],
                        fmtBytes($stagedSize),
                        $fmt,
                        $stdout, $stderr
                    );
                }
            }
        }
    }
}

// ---- Sensible defaults for the form (from previous POST or query) -------
$prefill = function (string $key, string $fallback = '') {
    return (string)($_POST[$key] ?? $_GET[$key] ?? $fallback);
};

?><!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>Fast Restore — Adminer</title>
<meta name="viewport" content="width=device-width, initial-scale=1">
<style>
  :root { color-scheme: light dark; }
  body { font-family: -apple-system, Segoe UI, Roboto, sans-serif; max-width: 760px; margin: 2em auto; padding: 0 1em; }
  h1 { margin: 0; }
  .desc { color: #666; margin: 0.5em 0 1.5em; }
  fieldset { border: 1px solid #ccc; padding: 1em 1.5em; margin: 1em 0; border-radius: 6px; }
  legend { padding: 0 0.5em; font-weight: bold; }
  label { display: block; margin: 0.7em 0 0.2em; font-weight: 500; }
  input[type=text], input[type=password], input[type=number], input[type=file], select {
    width: 100%; padding: 0.45em; box-sizing: border-box;
    border: 1px solid #aaa; border-radius: 4px; font: inherit;
  }
  input[type=file] { padding: 0.4em 0; border: none; }
  button { padding: 0.6em 1.4em; font-size: 1em; cursor: pointer; border: 0; border-radius: 4px; background: #2563eb; color: #fff; }
  button:hover { background: #1d4ed8; }
  .msg { white-space: pre-wrap; font-family: ui-monospace, Consolas, monospace; padding: 1em; border-radius: 6px; margin: 1em 0; font-size: 0.9em; line-height: 1.4; }
  .msg.ok    { background: #ecfdf5; border: 1px solid #10b981; color: #064e3b; }
  .msg.err   { background: #fef2f2; border: 1px solid #ef4444; color: #7f1d1d; }
  .limits { color: #888; font-size: 0.85em; margin-top: 0.3em; }
  .back { float: right; }
  .row { display: flex; gap: 1em; }
  .row > div { flex: 1; }
</style>
</head>
<body>

<a class="back" href="./">← Adminer</a>
<h1>Fast Database Restore</h1>
<p class="desc">
  Pipes the uploaded SQL dump through the native <code>mysql</code> or <code>psql</code> client.
  Bypasses Adminer's PHP row iteration — roughly an order of magnitude faster on multi-GB dumps.
  Detected formats: <code>.sql</code>, <code>.sql.gz</code>, <code>.sql.zst</code>.
</p>

<?php if ($msg): ?>
  <div class="msg <?= $ok ? 'ok' : 'err' ?>"><?= h($msg) ?></div>
<?php endif; ?>

<form method="post" enctype="multipart/form-data">
  <fieldset>
    <legend>Target</legend>
    <div class="row">
      <div>
        <label>Engine</label>
        <select name="engine" id="engine">
          <option value="mysql"<?= $engine === 'mysql' ? ' selected' : '' ?>>MySQL / MariaDB</option>
          <option value="pgsql"<?= $engine === 'pgsql' ? ' selected' : '' ?>>PostgreSQL</option>
        </select>
      </div>
      <div>
        <label>Host</label>
        <input type="text" name="host" required value="<?= h($prefill('host', $engine === 'pgsql' ? 'postgres' : 'mysql-primary')) ?>">
      </div>
      <div>
        <label>Port</label>
        <input type="number" name="port" id="port" required value="<?= h($prefill('port', (string)$defaultPort)) ?>">
      </div>
    </div>
    <label>User</label>
    <input type="text" name="user" required value="<?= h($prefill('user', $engine === 'pgsql' ? 'postgres' : 'root')) ?>">
    <label>Password</label>
    <input type="password" name="password" autocomplete="off">
    <input type="hidden" name="token" value="<?= h($formToken) ?>">
    <label>Database (must already exist)</label>
    <input type="text" name="db" required value="<?= h($prefill('db')) ?>">
  </fieldset>

  <fieldset>
    <legend>SQL dump file</legend>
    <input type="file" name="dump" required>
    <div class="limits">
      Max upload: <code><?= h((string)ini_get('upload_max_filesize')) ?></code> /
      max POST: <code><?= h((string)ini_get('post_max_size')) ?></code>.
      The file is staged to <code>/tmp</code> on the server before the client ingests it.
    </div>
  </fieldset>

  <p><button type="submit">Restore</button></p>
</form>

<script>
  // Follow the engine with its default port, unless the field was edited.
  (function () {
    var engine = document.getElementById('engine'), port = document.getElementById('port');
    var defaults = { mysql: '3306', pgsql: '5432' };
    engine.addEventListener('change', function () {
      if (port.value === '' || port.value === defaults.mysql || port.value === defaults.pgsql) {
        port.value = defaults[engine.value];
      }
    });
  })();
</script>

</body>
</html>
