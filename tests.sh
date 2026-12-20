#!/bin/sh
# Smoke tests for the three adminer image flavors.
#
#   ./tests.sh                                            # builds all three
#                                                          # flavors in both driver
#                                                          # sets, tests all of them
#   IMAGE=<ref> FLAVOR=<nginx|standalone|fpm> ./tests.sh  # tests one already-built
#                                                          # image, builds nothing (this
#                                                          # is how CI calls it, via the
#                                                          # reusable workflow's
#                                                          # test-command input)
#   DRIVERS=mysql                                         # with IMAGE: the image is a
#                                                          # MySQL-only build
set -eu

GREEN='\033[0;32m'
RED='\033[0;31m'
BOLD='\033[1m'
NC='\033[0m'

PASS=0
FAIL=0

pass() { PASS=$((PASS + 1)); printf "  ${GREEN}✓${NC} %s\n" "$1"; }
fail() { FAIL=$((FAIL + 1)); printf "  ${RED}✗${NC} %s\n" "$1"; }

check() {
    desc="$1"; shift
    if eval "$@" > /dev/null 2>&1; then
        pass "$desc"
    else
        fail "$desc"
    fi
}

has_ext() { docker exec "$1" php -m | grep -qix "$2"; }
has_bin() { docker exec "$1" test -x "$2"; }

DRIVERS="${DRIVERS:-all}"

# Every database Adminer can reach needs either a PHP extension or, for the
# HTTP/socket drivers, just the vendored driver plugin. MS SQL goes through
# pdo_dblib (FreeTDS); see build/ext.sh for why there is no sqlsrv.
ALL_EXTENSIONS="mysqli pdo_mysql pgsql pdo_pgsql sqlite3 pdo_sqlite pdo_dblib oci8 mongodb zip zstd"
MYSQL_EXTENSIONS="mysqli pdo_mysql zip zstd"
ALL_DRIVERS="MySQL PostgreSQL SQLite MS_SQL Oracle ClickHouse Elasticsearch MongoDB Redis SimpleDB"

check_extensions() {
    if [ "$DRIVERS" = "mysql" ]; then exts=$MYSQL_EXTENSIONS; else exts=$ALL_EXTENSIONS; fi
    for ext in $exts; do
        check "ext $ext" "has_ext $1 $ext"
    done
    # The PHP side has to load cleanly: a missing shared library behind
    # pdo_dblib or oci8 shows up as a startup warning, not as a missing module.
    check "php starts without warnings" '[ -z "$(docker exec '"$1"' php -r "" 2>&1)" ]'
}

check_clients() {
    check "client mysql"      "has_bin $1 /usr/bin/mysql"
    check "client mysqldump"  "has_bin $1 /usr/bin/mysqldump"
    check "client zstd/pigz"  "has_bin $1 /usr/bin/zstd && has_bin $1 /usr/bin/pigz"
    # MySQL 8 accounts default to caching_sha2_password; the client loads it
    # as a plugin, and a missing one only shows up at login.
    check "mysql auth plugin caching_sha2_password" \
        "docker exec $1 test -f /usr/lib/mariadb/plugin/caching_sha2_password.so && docker exec $1 grep -q plugin-dir=/usr/lib/mariadb/plugin /etc/my.cnf"
    [ "$DRIVERS" = "mysql" ] && return
    check "client psql"       "has_bin $1 /usr/bin/psql"
    check "client pg_dump"    "has_bin $1 /usr/bin/pg_dump"
    check "client sqlite3"    "has_bin $1 /usr/bin/sqlite3"
    check "pg_dump allowed by open_basedir" \
        'docker exec '"$1"' php -d open_basedir=/app:/tmp:/usr/bin:/usr/libexec/postgresql18 -r "exit(is_executable(\"/usr/bin/pg_dump\") ? 0 : 1);"'
}

# The login page lists one <option> per registered driver, so a single fetch
# proves the compiled-in drivers AND the vendored driver plugins loaded. The
# MySQL-only build must offer MySQL and nothing else.
check_drivers() {
    body=$(curl -s "$1")
    for driver in $ALL_DRIVERS; do
        driver=$(printf '%s' "$driver" | tr _ ' ')
        if [ "$DRIVERS" = "mysql" ] && [ "$driver" != "MySQL" ]; then
            if printf '%s' "$body" | grep -q ">$driver<"; then
                fail "driver $driver not offered"
            else
                pass "driver $driver not offered"
            fi
        elif printf '%s' "$body" | grep -q "$driver"; then
            pass "driver $driver offered"
        else
            fail "driver $driver offered"
        fi
    done
}

check_runtime() {
    check "tini PID 1"                 'docker exec '"$1"' cat /proc/1/cmdline | tr "\0" " " | grep -q tini'
    check "no build toolchain"         '! docker exec '"$1"' sh -c "command -v gcc || command -v phpize"'
    check "no stray adminer-mysql.php" '! docker exec '"$1"' test -e /app/adminer-mysql.php'
}

# Every flavor ships a Docker HEALTHCHECK; wait on it instead of a fixed
# sleep so a slow-starting (or CPU-starved CI) container doesn't produce
# spurious failures.
wait_healthy() {
    n=0
    while [ "$n" -lt 30 ]; do
        [ "$(docker inspect -f '{{.State.Health.Status}}' "$1" 2>/dev/null)" = "healthy" ] && return 0
        n=$((n + 1))
        sleep 1
    done
    return 1
}

STARTED=""
start() {
    name="$1"; shift
    docker rm -f "$name" > /dev/null 2>&1 || true
    docker run -d --name "$name" --label claude.adhoc=1 --health-interval 2s --health-timeout 30s "$@" > /dev/null
    STARTED="$STARTED $name"
    # If it never goes healthy the checks below will report the real failure.
    wait_healthy "$name" || true
}

cleanup() {
    printf "\n${BOLD}Cleaning up...${NC}\n"
    if [ -n "$STARTED" ]; then
        # shellcheck disable=SC2086 # STARTED is a space-separated list of names
        docker rm -f $STARTED > /dev/null 2>&1 || true
    fi
    if [ -n "${RESTORE_TMP:-}" ]; then
        rm -rf "$RESTORE_TMP"
    fi
}
trap cleanup EXIT

cd "$(dirname "$0")"

# Unique per run: other containers share the Docker host.
P="adminer-test-$$"

# ── Fast restore (restore.php) ──────────────────────────────────
# The page pipes an uploaded dump into the mysql and psql clients, so it must refuse anyone without
# an Adminer login and must not let the dump run client-side commands.
RESTORE_PW=restore-test-pw
db_ip() { docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$1"; }
# page_token HTML: the hidden CSRF token of restore.php's form.
page_token() { sed -n "s/.*name=\"token\" value=\"\([^\"]*\)\".*/\1/p" | head -1; }
# adminer_login BASE JAR DRIVER SERVER USER [PASSWORD]: log in to a database through Adminer's own login form and
# follow the redirect that makes Adminer connect. adminer_login_pending is the same POST without following it:
# Adminer stores the credentials in the session but never tries them.
_adminer_login() {
    tok=$(curl -s --max-time 30 -b "$2" -c "$2" "$1/" | sed -n "s/.*name='token' value='\([^']*\)'.*/\1/p" | head -1)
    curl -s --max-time 60 -o /dev/null -b "$2" -c "$2" $7 \
        --data-urlencode "auth[driver]=$3" --data-urlencode "auth[server]=$4" \
        --data-urlencode "auth[username]=$5" --data-urlencode "auth[password]=$6" \
        --data-urlencode "auth[db]=" --data-urlencode "token=$tok" "$1/"
}
adminer_login() { _adminer_login "$1" "$2" "$3" "$4" "$5" "${6:-$RESTORE_PW}" -L; }
adminer_login_pending() { _adminer_login "$1" "$2" "$3" "$4" "$5" "${6:-$RESTORE_PW}" ""; }
# restore_post BASE JAR ENGINE HOST PORT USER DB FILE TOKEN: the form POST, body on stdout. RPW overrides the
# posted password, RMAX the curl timeout.
restore_post() {
    curl -s --max-time "${RMAX:-120}" -b "$2" -w '\nHTTP %{http_code} %{redirect_url}\n' \
        --form-string "engine=$3" --form-string "host=$4" --form-string "port=$5" --form-string "user=$6" \
        --form-string "password=${RPW:-$RESTORE_PW}" --form-string "db=$7" --form-string "token=$9" \
        -F "dump=@$8" "$1/restore.php"
}
# fresh_token BASE JAR ENGINE: a CSRF token from the restore page as this session sees it.
fresh_token() { curl -s --max-time 30 -b "$2" "$1/restore.php?engine=$3" | page_token; }
# restore_dirs_gone ADM: no restore work directory is left in /tmp, within 30 s.
restore_dirs_gone() {
    for _ in $(seq 1 30); do
        [ -z "$(docker exec "$1" sh -c 'ls -d /tmp/restore-* 2>/dev/null')" ] && return 0
        sleep 1
    done
    return 1
}
pg_count() { docker exec "$PG" psql -U postgres -d "${2:-restoredb}" -tAc "select count(*) from $1" 2>/dev/null; }
my_count() { docker exec "$MY" mysql -uroot -p"$RESTORE_PW" "${2:-restoredb}" -N -e "select count(*) from $1" 2>/dev/null; }

# shellcheck disable=SC2034 # out is read by the evals in check()
test_restore() {
    adm="$1"; base="$2"
    RESTORE_ADM="$adm"; RESTORE_BASE="$base"
    printf "\n${BOLD}restore.php: login, CSRF, client hardening, work files${NC}\n"
    RT="$(mktemp -d "${TMPDIR:-/tmp}/lwa-adminer-restore-XXXXXX")"
    RESTORE_TMP="$RT"
    PG="$P-pg"; MY="$P-my"
    start "$P-my" -e MYSQL_ROOT_PASSWORD="$RESTORE_PW" -e MYSQL_DATABASE=restoredb \
        --health-cmd "mysqladmin ping -h 127.0.0.1 -p$RESTORE_PW" mysql:8.4
    MYIP="$(db_ip "$MY")"
    if [ "$DRIVERS" = all ]; then
        start "$P-pg" -e POSTGRES_PASSWORD="$RESTORE_PW" -e POSTGRES_DB=restoredb \
            --health-cmd "pg_isready -h 127.0.0.1 -U postgres -d restoredb" postgres:19
        PGIP="$(db_ip "$PG")"
    fi

    # What a dump with client-side commands in it looks like; every one of them would run as www-data.
    printf '\\! echo pwned > /tmp/pwned\nSELECT 1;\n' > "$RT/evil-pg.sql"
    printf 'SELECT 1;\n\\! echo pwned > /tmp/pwned\nsystem echo pwned > /tmp/pwned\n\\. /etc/passwd\nSELECT 2;\n' > "$RT/evil-my.sql"
    printf 'CREATE TABLE evil_pg (a int);\n\\! echo pwned > /tmp/pwned\n' > "$RT/evil-pg-table.sql"
    printf 'CREATE TABLE evil_my (a int);\nsystem echo pwned > /tmp/pwned\n' > "$RT/evil-my-table.sql"
    printf 'CREATE TABLE csrf_pg (a int);\n' > "$RT/csrf-pg.sql"
    printf 'CREATE TABLE csrf_my (a int);\n' > "$RT/csrf-my.sql"
    printf 'CREATE TABLE ok_my (a int);\nINSERT INTO ok_my VALUES (1), (2);\n' > "$RT/ok-my.sql"
    # pg_dump 17.6+ brackets its output in \restrict / \unrestrict, and writes data rows with COPY.
    printf -- '--\n-- PostgreSQL database dump\n--\n\n\\restrict kT3sGvQ0wzX\n\nCREATE TABLE ok_pg (a int, b text);\nCOPY ok_pg (a, b) FROM stdin;\n1\tone\n2\tt\\\\wo\n\\.\n\n--\n-- PostgreSQL database dump complete\n--\n\n\\unrestrict kT3sGvQ0wzX\n\n' > "$RT/ok-pg.sql"
    gzip -k "$RT/ok-pg.sql"

    # (a) no login: a bare cookie, or a session that never logged in, is sent to the login page.
    for engine in mysql pgsql; do
        [ "$engine" = pgsql ] && [ "$DRIVERS" != all ] && continue
        if [ "$engine" = pgsql ]; then h=$PGIP; port=5432; u=postgres; f=$RT/evil-pg-table.sql; else h=$MYIP; port=3306; u=root; f=$RT/evil-my-table.sql; fi
        check "restore $engine: forged cookie is redirected, nothing runs" \
            '[ "$(curl -s --max-time 60 -o /dev/null -b adminer_sid=forged -w "%{http_code}" -F engine='"$engine"' -F host='"$h"' -F port='"$port"' -F user='"$u"' -F password='"$RESTORE_PW"' -F db=restoredb -F "dump=@'"$f"'" "'"$base"'/restore.php")" = 302 ] && ! docker exec '"$adm"' test -e /tmp/pwned'
    done
    check "restore: no cookie is redirected to the login page" \
        '[ "$(curl -s --max-time 30 -o /dev/null -w "%{http_code} %{redirect_url}" "'"$base"'/restore.php")" = "302 '"$base"'/" ]'
    : > "$RT/anon.jar"
    curl -s --max-time 30 -o /dev/null -c "$RT/anon.jar" "$base/"
    check "restore: an Adminer session without a login is redirected" \
        '[ "$(curl -s --max-time 30 -o /dev/null -b '"$RT"'/anon.jar -w "%{http_code}" "'"$base"'/restore.php")" = 302 ]'

    adminer_login "$base" "$RT/my.jar" server "$MYIP" root
    check "restore mysql: a logged-in session gets the form with a CSRF token" \
        '[ -n "$(fresh_token '"$base"' '"$RT"'/my.jar mysql)" ]'
    MYTOK="$(fresh_token "$base" "$RT/my.jar" mysql)"
    out="$(restore_post "$base" "$RT/my.jar" mysql "$MYIP" 3306 root restoredb "$RT/ok-my.sql" "$MYTOK")"
    check "restore mysql: a logged-in session restores a dump" 'printf "%s" "$out" | grep -q "Restore completed" && [ "$(my_count ok_my)" = 2 ]'

    # (c) client-side commands in the dump do not run (the dump itself may fail or not).
    MYTOK="$(fresh_token "$base" "$RT/my.jar" mysql)"
    docker exec "$adm" rm -f /tmp/pwned
    restore_post "$base" "$RT/my.jar" mysql "$MYIP" 3306 root restoredb "$RT/evil-my.sql" "$MYTOK" > /dev/null
    check "restore mysql: \\! and system in the dump do not execute" '! docker exec '"$adm"' test -e /tmp/pwned'

    # (d) CSRF: the POST needs Adminer's token.
    out="$(restore_post "$base" "$RT/my.jar" mysql "$MYIP" 3306 root restoredb "$RT/csrf-my.sql" "")"
    check "restore mysql: a POST without a CSRF token is refused" 'printf "%s" "$out" | grep -q "Invalid CSRF token" && [ -z "$(my_count csrf_my)" ]'
    out="$(restore_post "$base" "$RT/my.jar" mysql "$MYIP" 3306 root restoredb "$RT/csrf-my.sql" "$MYTOK:x")"
    check "restore mysql: a forged CSRF token is refused" 'printf "%s" "$out" | grep -q "Invalid CSRF token" && [ -z "$(my_count csrf_my)" ]'

    # (e) the target has to be a server and user the session is logged in to.
    MYTOK="$(fresh_token "$base" "$RT/my.jar" mysql)"
    out="$(restore_post "$base" "$RT/my.jar" mysql "$MYIP" 3306 other restoredb "$RT/csrf-my.sql" "$MYTOK")"
    check "restore mysql: another user than the logged-in one is refused" 'printf "%s" "$out" | grep -q "No Adminer login" && [ -z "$(my_count csrf_my)" ]'
    out="$(restore_post "$base" "$RT/my.jar" mysql 127.0.0.1 3306 root restoredb "$RT/csrf-my.sql" "$MYTOK")"
    check "restore mysql: another server than the logged-in one is refused" 'printf "%s" "$out" | grep -q "No Adminer login" && [ -z "$(my_count csrf_my)" ]'
    out="$(restore_post "$base" "$RT/my.jar" mysql "$MYIP" 3307 root restoredb "$RT/csrf-my.sql" "$MYTOK")"
    check "restore mysql: another port than the logged-in one is refused" 'printf "%s" "$out" | grep -q "No Adminer login"'

    # (f) a login that was only POSTed proves nothing: Adminer keeps the credentials in the session when the
    # form is submitted and checks them when the redirect is followed. Such a session has to be treated as
    # logged out (its CSRF token, the one on Adminer's login page, is valid for restore.php too).
    docker exec "$adm" rm -f /tmp/pwned
    adminer_login_pending "$base" "$RT/pend.jar" server "$MYIP" root
    PENDTOK="$(curl -s --max-time 30 -b "$RT/pend.jar" "$base/" | sed -n "s/.*name='token' value='\([^']*\)'.*/\1/p" | head -1)"
    check "restore mysql: a login that was posted but never completed is redirected" \
        '[ -n "$PENDTOK" ] && [ "$(curl -s --max-time 30 -o /dev/null -b "$RT/pend.jar" -w "%{http_code}" "'"$base"'/restore.php")" = 302 ]'
    out="$(restore_post "$base" "$RT/pend.jar" mysql "$MYIP" 3306 root restoredb "$RT/evil-my-table.sql" "$PENDTOK")"
    check "restore mysql: a POST on a login that was never completed runs nothing" \
        'printf "%s" "$out" | grep -q "HTTP 302" && [ -z "$(my_count evil_my)" ] && ! docker exec '"$adm"' test -e /tmp/pwned'
    # A completed login for root does not cover a later POSTed (unverified) password for root.
    cp "$RT/my.jar" "$RT/my-wrong.jar"
    adminer_login_pending "$base" "$RT/my-wrong.jar" server "$MYIP" root wrong-pw
    MYTOK="$(fresh_token "$base" "$RT/my-wrong.jar" mysql)"
    out="$(RPW=wrong-pw restore_post "$base" "$RT/my-wrong.jar" mysql "$MYIP" 3306 root restoredb "$RT/csrf-my.sql" "$MYTOK")"
    check "restore mysql: a password Adminer never accepted for that login is refused" \
        'printf "%s" "$out" | grep -q "No Adminer login" && [ -z "$(my_count csrf_my)" ]'

    # (g) a database, user or host name is never an option: the old command line took the database name as a
    # bare argument, so `--skip-sandbox` switched the sandbox off and `--local-infile=1` let the server read
    # a local file.
    docker exec "$MY" mysql -uroot -p"$RESTORE_PW" restoredb -e "create table lf (line text); set global local_infile=1" 2>/dev/null
    printf 'LOAD DATA LOCAL INFILE '"'"'/etc/passwd'"'"' INTO TABLE restoredb.lf;\n' > "$RT/infile-my.sql"
    for dbname in --skip-sandbox --local-infile=1 '--sandbox=0'; do
        docker exec "$adm" rm -f /tmp/pwned
        MYTOK="$(fresh_token "$base" "$RT/my.jar" mysql)"
        restore_post "$base" "$RT/my.jar" mysql "$MYIP" 3306 root "$dbname" "$RT/evil-my.sql" "$MYTOK" > /dev/null
        check "restore mysql: database name $dbname does not switch the sandbox off" '! docker exec '"$adm"' test -e /tmp/pwned'
        MYTOK="$(fresh_token "$base" "$RT/my.jar" mysql)"
        restore_post "$base" "$RT/my.jar" mysql "$MYIP" 3306 root "$dbname" "$RT/infile-my.sql" "$MYTOK" > /dev/null
        check "restore mysql: database name $dbname does not let the server read a local file" '[ "$(my_count lf)" = 0 ]'
    done
    MYTOK="$(fresh_token "$base" "$RT/my.jar" mysql)"
    out="$(restore_post "$base" "$RT/my.jar" mysql "$MYIP" 3306 root restoredb "$RT/infile-my.sql" "$MYTOK")"
    check "restore mysql: LOAD DATA LOCAL INFILE in the dump is refused by the client" '[ "$(my_count lf)" = 0 ]'
    out="$(restore_post "$base" "$RT/my.jar" mysql "$MYIP" 3306 --user=root restoredb "$RT/csrf-my.sql" "$MYTOK")"
    check "restore mysql: a user name starting with a dash is refused" 'printf "%s" "$out" | grep -q "must not start with a dash"'
    out="$(restore_post "$base" "$RT/my.jar" mysql --host=x 3306 root restoredb "$RT/csrf-my.sql" "$MYTOK")"
    check "restore mysql: a host name starting with a dash is refused" 'printf "%s" "$out" | grep -q "must not start with a dash"'

    # (h) the client commands the sandbox lets through. --sandbox refuses \! system source \. tee \T (and
    # pager is ignored in batch mode); \e / edit are allowed by it and would start $EDITOR (vi in this image),
    # so the pipeline's EDITOR and VISUAL are /bin/false.
    docker exec "$adm" sh -c 'rm -f /tmp/pwned-*; printf "CREATE TABLE src_my (a int);\n" > /tmp/lwa-inc.sql'
    for c in '\! echo x > /tmp/pwned-bang' 'system echo x > /tmp/pwned-system' '\T /tmp/pwned-tee-short' \
             'tee /tmp/pwned-tee' 'pager cat > /tmp/pwned-pager' '\P cat > /tmp/pwned-p' \
             'source /tmp/lwa-inc.sql' '\. /tmp/lwa-inc.sql'; do
        printf 'select 1;\n%s\nselect 2;\n' "$c" > "$RT/cmd-my.sql"
        MYTOK="$(fresh_token "$base" "$RT/my.jar" mysql)"
        restore_post "$base" "$RT/my.jar" mysql "$MYIP" 3306 root restoredb "$RT/cmd-my.sql" "$MYTOK" > /dev/null
    done
    check "restore mysql: \\! system \\T tee pager \\P source and \\. in a dump do nothing" \
        '! docker exec '"$adm"' sh -c "ls /tmp/pwned-* 2>/dev/null | grep -q ." && [ -z "$(my_count src_my)" ]'
    for c in '\e' 'edit' '\edit'; do
        printf 'select 1;\n%s\nselect 2;\n' "$c" > "$RT/cmd-my.sql"
        MYTOK="$(fresh_token "$base" "$RT/my.jar" mysql)"
        out="$(restore_post "$base" "$RT/my.jar" mysql "$MYIP" 3306 root restoredb "$RT/cmd-my.sql" "$MYTOK")"
        check "restore mysql: $c in a dump starts /bin/false, not an editor" \
            'printf "%s" "$out" | grep -q "/bin/false"'
    done

    # (i) the work files: a private 0700 directory while the client runs (the dump sleeps, and curl hangs
    # up on the page after 3 s), nothing left behind when the client is done, failed, or the browser left.
    printf 'select sleep(10);\n' > "$RT/sleep-my.sql"
    MYTOK="$(fresh_token "$base" "$RT/my.jar" mysql)"
    ( RMAX=3; restore_post "$base" "$RT/my.jar" mysql "$MYIP" 3306 root restoredb "$RT/sleep-my.sql" "$MYTOK" ) > /dev/null 2>&1 || true
    check "restore mysql: the work directory and its files are private while the client runs" \
        '[ "$(docker exec '"$adm"' sh -c "stat -c %a /tmp/restore-*; stat -c %a /tmp/restore-*/*" | sort -u | tr "\n" " ")" = "600 700 " ]'
    check "restore mysql: nothing is left in /tmp once the client finished after the browser left" \
        'restore_dirs_gone '"$adm"
    MYTOK="$(fresh_token "$base" "$RT/my.jar" mysql)"
    out="$(restore_post "$base" "$RT/my.jar" mysql "$MYIP" 3306 root no_such_db "$RT/csrf-my.sql" "$MYTOK")"
    check "restore mysql: a failed restore leaves no work files" \
        'printf "%s" "$out" | grep -q "Restore FAILED" && [ -z "$(docker exec '"$adm"' sh -c "ls -d /tmp/restore-* 2>/dev/null")" ]'


    [ "$DRIVERS" = all ] || return 0
    adminer_login "$base" "$RT/pg.jar" pgsql "$PGIP" postgres
    PGTOK="$(fresh_token "$base" "$RT/pg.jar" pgsql)"
    check "restore pgsql: a logged-in session gets the form with a CSRF token" '[ -n "$PGTOK" ]'
    out="$(restore_post "$base" "$RT/pg.jar" pgsql "$PGIP" 5432 postgres restoredb "$RT/ok-pg.sql.gz" "$PGTOK")"
    check "restore pgsql: a logged-in session restores a pg_dump-style gzip dump" 'printf "%s" "$out" | grep -q "Restore completed" && [ "$(pg_count ok_pg)" = 2 ]'

    PGTOK="$(fresh_token "$base" "$RT/pg.jar" pgsql)"
    docker exec "$adm" rm -f /tmp/pwned
    restore_post "$base" "$RT/pg.jar" pgsql "$PGIP" 5432 postgres restoredb "$RT/evil-pg.sql" "$PGTOK" > /dev/null
    check "restore pgsql: \\! in the dump does not execute" '! docker exec '"$adm"' test -e /tmp/pwned'
    PGTOK="$(fresh_token "$base" "$RT/pg.jar" pgsql)"
    docker exec "$adm" rm -f /tmp/pwned
    out="$(restore_post "$base" "$RT/pg.jar" pgsql "$PGIP" 5432 postgres restoredb "$RT/evil-pg-table.sql" "$PGTOK")"
    check "restore pgsql: a dump with a backslash command is refused as a whole" \
        'printf "%s" "$out" | grep -q "Restore FAILED" && [ -z "$(pg_count evil_pg)" ] && ! docker exec '"$adm"' test -e /tmp/pwned'

    out="$(restore_post "$base" "$RT/pg.jar" pgsql "$PGIP" 5432 postgres restoredb "$RT/csrf-pg.sql" "")"
    check "restore pgsql: a POST without a CSRF token is refused" 'printf "%s" "$out" | grep -q "Invalid CSRF token" && [ -z "$(pg_count csrf_pg)" ]'
    PGTOK="$(fresh_token "$base" "$RT/pg.jar" pgsql)"
    out="$(restore_post "$base" "$RT/pg.jar" pgsql "$PGIP" 5432 other restoredb "$RT/csrf-pg.sql" "$PGTOK")"
    check "restore pgsql: another user than the logged-in one is refused" 'printf "%s" "$out" | grep -q "No Adminer login" && [ -z "$(pg_count csrf_pg)" ]'
    out="$(restore_post "$base" "$RT/pg.jar" mysql "$MYIP" 3306 root restoredb "$RT/csrf-my.sql" "$PGTOK")"
    check "restore: a pgsql login does not authorize a mysql target" 'printf "%s" "$out" | grep -q "No Adminer login"'

    # A connection string in the database name must stay a database name: it used to reach psql as
    # --dbname=, where libpq reads host=... (another server) and sslkeylogfile=<path> (appends to any
    # file www-data can write, /app/*.php included).
    for dbname in "host=$MYIP port=3306 dbname=restoredb sslkeylogfile=/app/x.php" \
                  "postgresql://$MYIP:3306/restoredb?sslkeylogfile=/app/x.php" "--help"; do
        PGTOK="$(fresh_token "$base" "$RT/pg.jar" pgsql)"
        out="$(restore_post "$base" "$RT/pg.jar" pgsql "$PGIP" 5432 postgres "$dbname" "$RT/csrf-pg.sql" "$PGTOK")"
        check "restore pgsql: database name $dbname is not a connection string" \
            '! printf "%s" "$out" | grep -q "port 3306" && ! printf "%s" "$out" | grep -q "Restore completed" && ! docker exec '"$adm"' test -e /app/x.php'
    done
    # psql reads ~/.psqlrc before anything else unless it is told not to.
    whome="$(docker exec "$adm" awk -F: '$1 == "www-data" { print $6 }' /etc/passwd)"
    docker exec "$adm" rm -f /tmp/pwned
    docker exec "$adm" sh -c 'mkdir -p "$1" && printf "%s\n" "\\! echo x > /tmp/pwned" > "$1/.psqlrc"' sh "$whome"
    printf 'SELECT 1;\n' > "$RT/select1.sql"
    PGTOK="$(fresh_token "$base" "$RT/pg.jar" pgsql)"
    out="$(restore_post "$base" "$RT/pg.jar" pgsql "$PGIP" 5432 postgres restoredb "$RT/select1.sql" "$PGTOK")"
    check "restore pgsql: a psqlrc in the home directory does not run" \
        'printf "%s" "$out" | grep -q "Restore completed" && ! docker exec '"$adm"' test -e /tmp/pwned'
    docker exec "$adm" rm -f "$whome/.psqlrc"
    PGTOK="$(fresh_token "$base" "$RT/pg.jar" pgsql)"
    out="$(restore_post "$base" "$RT/pg.jar" pgsql "$PGIP" 5432 postgres no_such_db "$RT/csrf-pg.sql" "$PGTOK")"
    check "restore pgsql: a failed restore leaves no work files" \
        'printf "%s" "$out" | grep -q "Restore FAILED" && [ -z "$(docker exec '"$adm"' sh -c "ls -d /tmp/restore-* 2>/dev/null")" ]'
}

# Failed logins at restore.php are counted per client address: 10 in 30 minutes block the address.
# shellcheck disable=SC2034 # code, tries and out are read by the evals in check()
test_restore_throttle() {
    adm="$RESTORE_ADM"; base="$RESTORE_BASE"
    docker exec "$adm" rm -f /tmp/adminer-restore-throttle
    code=""; tries=0
    for tries in 1 2 3 4 5 6 7 8 9 10 11 12; do
        MYTOK="$(fresh_token "$base" "$RT/my.jar" mysql)"
        out="$(restore_post "$base" "$RT/my.jar" mysql "$MYIP" 3306 other restoredb "$RT/csrf-my.sql" "$MYTOK")"
        case "$out" in *"HTTP 429"*) code=429; break ;; esac
    done
    check "restore: the 11th failed login in a row is answered 429" '[ "$code" = 429 ] && [ "$tries" = 11 ]'
    MYTOK="$(fresh_token "$base" "$RT/my.jar" mysql)"
    out="$(restore_post "$base" "$RT/my.jar" mysql "$MYIP" 3306 root restoredb "$RT/csrf-my.sql" "$MYTOK")"
    check "restore: a blocked address is refused even with a good login" 'printf "%s" "$out" | grep -q "HTTP 429" && [ -z "$(my_count csrf_my)" ]'
    docker exec "$adm" rm -f /tmp/adminer-restore-throttle
}

test_standalone() {
    image="$1"
    name="test-standalone"
    printf "\n${BOLD}standalone (php -S :8080)${NC}\n"
    # Ephemeral host port: a fixed one collides with a parallel CI matrix job.
    start "$name" -p 127.0.0.1::8080 "$image"
    base="http://$(docker port "$name" 8080/tcp | head -1)"

    check "container running"          '[ "$(docker inspect -f "{{.State.Running}}" '"$name"')" = "true" ]'
    check "runs as www-data"           '[ "$(docker exec '"$name"' whoami)" = "www-data" ]'
    check "HTTP 200"                   'curl -sf '"$base"'/'
    check "forks CLI server workers"   '[ "$(docker top '"$name"' | grep -c "php -S")" -gt 1 ]'
    check "opcache on in CLI SAPI"     'docker exec '"$name"' php -r "exit(is_array(opcache_get_status(false)) ? 0 : 1);"'
    check_extensions "$name"
    check_clients "$name"
    check_drivers "$base/"
    check_runtime "$name"
    test_restore "$name" "$base"
    test_restore_throttle
}

test_nginx() {
    image="$1"
    name="test-nginx"
    printf "\n${BOLD}nginx (php-fpm + nginx :8080)${NC}\n"
    start "$name" -p 127.0.0.1::8080 "$image"
    base="http://$(docker port "$name" 8080/tcp | head -1)"

    check "container running"          '[ "$(docker inspect -f "{{.State.Running}}" '"$name"')" = "true" ]'
    check "HTTP 200"                   'curl -sf '"$base"'/'
    check "healthcheck ping"           'docker exec '"$name"' curl -sf http://127.0.0.1:8080/ping.php | grep -q pong'
    check "server_tokens off"          '! curl -sI '"$base"'/ 2>&1 | grep -q "nginx/"'
    check "X-Robots-Tag header"        'curl -sI '"$base"'/robots.txt 2>&1 | grep -qi X-Robots-Tag'
    check "fpm pool scaled to CPUs"    '[ "$(docker top '"$name"' | grep -c "pool www")" -gt 1 ]'
    check "gzip on html"               'curl -s -H "Accept-Encoding: gzip" -D - -o /dev/null '"$base"'/ | grep -qi "content-encoding: gzip"'
    check "Vary: Accept-Encoding"      'curl -s -H "Accept-Encoding: gzip" -D - -o /dev/null '"$base"'/ | grep -qi "vary:.*accept-encoding"'
    check_extensions "$name"
    check_clients "$name"
    check_drivers "$base/"
    check_runtime "$name"
    test_restore "$name" "$base"
    test_restore_throttle
}

test_fpm() {
    image="$1"
    name="test-fpm"
    printf "\n${BOLD}fpm (php-fpm :9000)${NC}\n"
    start "$name" "$image"

    check "container running"          '[ "$(docker inspect -f "{{.State.Running}}" '"$name"')" = "true" ]'
    check "runs as www-data"           '[ "$(docker exec '"$name"' whoami)" = "www-data" ]'
    check "php-fpm on :9000"           'docker exec '"$name"' php -r "@fsockopen(\"127.0.0.1\",9000) or exit(1);"'
    check_extensions "$name"
    check_clients "$name"
    check_runtime "$name"

    printf "\n${BOLD}pool sizing${NC}\n"
    scale="test-scale"
    start "$scale" -e PHP_FPM_PM=static -e PHP_FPM_MAX_CHILDREN=3 "$image"
    check "PHP_FPM_MAX_CHILDREN honored" '[ "$(docker top '"$scale"' | grep -c "pool www")" -eq 3 ]'
}

IMAGE="${IMAGE:-}"
FLAVOR="${FLAVOR:-}"

if [ -n "$IMAGE" ]; then
    case "$FLAVOR" in
        standalone) test_standalone "$IMAGE" ;;
        nginx)      test_nginx "$IMAGE" ;;
        fpm)        test_fpm "$IMAGE" ;;
        *)
            echo "FLAVOR must be one of: standalone, nginx, fpm (got '${FLAVOR:-<unset>}')" >&2
            exit 1
            ;;
    esac
else
    printf "${BOLD}Building images...${NC}\n"
    for drivers in all mysql; do
        for flavor in standalone nginx fpm; do
            docker build -q --build-arg DRIVERS="$drivers" -f "Dockerfile.$flavor" \
                -t "adminer-test:$drivers-$flavor" .
            pass "$drivers-$flavor built"
        done
    done

    for DRIVERS in all mysql; do
        printf "\n${BOLD}== DRIVERS=%s${NC}\n" "$DRIVERS"
        test_standalone "adminer-test:$DRIVERS-standalone"
        test_nginx "adminer-test:$DRIVERS-nginx"
        test_fpm "adminer-test:$DRIVERS-fpm"
    done
fi

# Results
printf "\n${BOLD}Results: ${GREEN}%d passed${NC}" "$PASS"
if [ "$FAIL" -gt 0 ]; then
    printf ", ${RED}%d failed${NC}\n" "$FAIL"
    exit 1
else
    printf ", %d failed${NC}\n" "$FAIL"
fi
