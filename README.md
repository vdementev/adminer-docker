# adminer

> **Deprecated.** This image is replaced by
> [`lotuswebagency/adminer`](https://hub.docker.com/r/lotuswebagency/adminer)
> ([source](https://github.com/LotusWebAgency/docker-images-adminer)). The December
> 2026 build is the last one: after it, no tag here gets another base-image,
> package or upstream update, and existing tags stay pullable as they are.
> Every tag has a same-named successor: `dementev/adminer:nginx` becomes `lotuswebagency/adminer:nginx`, and likewise `latest`, `standalone`, `fpm`, `mysql-only-*` and the version-pinned tags (the legacy `mysql-*` tags have no successor).
> Migration notes: [Migrating from `dementev/adminer`](https://github.com/LotusWebAgency/docker-images-adminer#migrating-from-dementevadminer).

Adminer 6 with every database driver it knows about, native parallel dumps, a
fast restore path, and a worker pool that sizes itself to the container's CPU
allowance.

Published as [`dementev/adminer`](https://hub.docker.com/r/dementev/adminer), built on
[`lotuswebagency/php`](https://hub.docker.com/r/lotuswebagency/php) 8.5 (Wolfi, PHP
compiled from source with PGO).

```yaml
services:
  adminer:
    image: dementev/adminer:latest
    ports: ["127.0.0.1:8080:8080"]
```

Bind it to loopback or put it behind the authentication you already have — this
is a database client with a login form, not something to publish.

## Tags

| Tag | What it is |
|---|---|
| `latest`, `nginx` | nginx + php-fpm on `:8080`. Use this one unless you have a reason not to. |
| `standalone` | PHP's built-in server on `:8080`. Fewer moving parts. |
| `fpm` | Bare php-fpm on `:9000`, for an existing web server in front. |
| `mysql-only-nginx`, `mysql-only-standalone`, `mysql-only-fpm` | MySQL and MariaDB only — the lightest build. See [MySQL-only build](#mysql-only-build). |
| `6.3.3-nginx`, `6.3-nginx`, `6.3.3-mysql-only-nginx`, … | The same tags, pinned to an Adminer version. |

Version tags are read out of the image *after* it is built and tested, so a tag
can never claim an Adminer version the image does not contain. Lifecycle and
pinning: [SUPPORT.md](SUPPORT.md).

The old `mysql-nginx` / `mysql-standalone` / `mysql-fpm` tags still point at the
same digests as the full images so nothing breaks — despite the name they carry
every driver. The MySQL-only build is `mysql-only-*`. `linux/amd64` only.

## Databases

| Database | Driver | Provided by |
|---|---|---|
| MySQL, MariaDB | built in | ext-mysqli, ext-pdo_mysql |
| PostgreSQL, CockroachDB | built in | ext-pgsql, ext-pdo_pgsql |
| SQLite | built in | ext-sqlite3, ext-pdo_sqlite |
| MS SQL | built in | ext-pdo_dblib (FreeTDS) |
| Oracle (beta) | built in | ext-oci8 |
| MongoDB | `adminer-drivers/mongo.php` | ext-mongodb |
| ClickHouse | `adminer-drivers/clickhouse.php` | HTTP |
| Elasticsearch, OpenSearch | `adminer-drivers/elastic.php` | HTTP |
| Redis, KeyDB | `adminer-drivers/redis.php` | sockets |
| Amazon SimpleDB | `adminer-drivers/simpledb.php` | HTTP |

Firebird is the one Adminer driver missing: since 6.2 it needs pdo_firebird,
and Wolfi packages no Firebird client library to build it against.

MS SQL goes through pdo_dblib and FreeTDS. Microsoft's sqlsrv extensions need
its ODBC driver, which links OpenSSL 3, and the base image carries only
OpenSSL 4; Adminer's MS SQL driver uses pdo_dblib on its own when sqlsrv is
absent.

The Oracle Instant Client is roughly a third of the image. Build with
`--build-arg WITH_ORACLE=false` to drop it along with ext-oci8.

## MySQL-only build

The `mysql-only-*` tags carry upstream's MySQL-only Adminer
(`adminer-<version>-mysql-en.php`) and nothing on top of the base for other
databases: no driver plugins, no FreeTDS, no Oracle Instant Client, no MongoDB
extension. The login page offers MySQL alone. The dump modes, Fast Restore,
tuning and flavors are the same as in the full build.

Build it from source with `--build-arg DRIVERS=mysql`.

## Faster dumps

The export page picks up extra output modes, all of which keep the data out of
PHP's row-by-row loop:

- **mysqldump → zstd** (MySQL) and **pg_dump → zstd** (PostgreSQL) — native
  client piped into `zstd -T0`, an order of magnitude quicker than Adminer's
  own dump on a large database.
- **gzip (pigz, parallel)** and **Zstandard (zstd CLI, parallel)** — available
  on every driver; Adminer generates the dump, the CLI compressor uses all
  cores instead of PHP's single-threaded zlib.

**Fast Restore** in the sidebar pipes an uploaded `.sql` / `.sql.gz` /
`.sql.zst` straight into the `mysql` or `psql` client — the PostgreSQL side
runs inside a single transaction with `ON_ERROR_STOP`, so a bad dump rolls
back instead of leaving half a database. It shows up on MySQL and PostgreSQL.

nginx serves HTML, CSS and JS with gzip; the export streams are left alone
(their content types aren't in the filter's list), so a dump is never
compressed twice.

## Tuning

`docker-entrypoint.sh` reads the container's CPU allowance (cgroup quota
included, so `--cpus=2` is respected) and sizes the worker pools from it.
Everything it sets can be overridden:

| Variable | Default | Applies to |
|---|---|---|
| `PHP_FPM_PM` | `dynamic` | nginx, fpm |
| `PHP_FPM_MAX_CHILDREN` | `cpus × 4`, 8–64 | nginx, fpm |
| `PHP_FPM_START_SERVERS` | `max_children / 4` | nginx, fpm |
| `PHP_FPM_MIN_SPARE_SERVERS` | `max_children / 8` | nginx, fpm |
| `PHP_FPM_MAX_SPARE_SERVERS` | `max_children / 2` | nginx, fpm |
| `PHP_FPM_MAX_REQUESTS` | `1000` | nginx, fpm |
| `PHP_CLI_SERVER_WORKERS` | `cpus`, 4–32 | standalone |
| `ADMINER_PORT` | `8080` | standalone |
| `MONGO_AUTH_SOURCE` | — | the MongoDB driver |

## Tests

`./tests.sh` builds all three flavors in both driver sets and asserts what the
image promises: it runs as `www-data`, tini is PID 1, every database extension
and client binary is present and PHP starts without warnings, all ten drivers
are offered on the login page (only MySQL on the MySQL-only build), the pool
sizes itself, and the nginx flavor sends its hardening headers and compresses
HTML but not the export streams. CI runs the same script per image against the
built image before anything can be published
(`IMAGE=… FLAVOR=nginx [DRIVERS=mysql] ./tests.sh` to test one you already
have).

## Security and provenance

Every published digest is built by the shared pipeline in
[vdementev/docker-workflows](https://github.com/vdementev/docker-workflows).
Pull requests build, test and scan without publishing; `main` is
branch-protected, so nothing reaches Docker Hub without a green check behind it.
A Trivy gate fails the build on any *fixable* CRITICAL or HIGH finding, and each
published digest carries an SBOM, max-mode SLSA provenance and a keyless Cosign
signature.

Verify what you pulled:

```sh
cosign verify \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  --certificate-identity-regexp '^https://github\.com/vdementev/docker-workflows/\.github/workflows/build-image\.yml@' \
  --certificate-github-workflow-repository vdementev/adminer-docker \
  dementev/adminer:latest
```

[SECURITY.md](SECURITY.md) is the reporting channel and the response
targets; [SUPPORT.md](SUPPORT.md) covers tag lifecycle, pinning and
patch cadence.

## Related images

The Lotus Web Agency image family on Docker Hub:

| Image | What it does |
|---|---|
| [`lotuswebagency/php`](https://hub.docker.com/r/lotuswebagency/php) — [source](https://github.com/LotusWebAgency/docker-images-php) | PHP 7.0 to 8.5 compiled from source on Wolfi, hardened and signed |
| [`lotuswebagency/mysql-percona`](https://hub.docker.com/r/lotuswebagency/mysql-percona) — [source](https://github.com/LotusWebAgency/docker-images-mysql-percona) | Percona Server for MySQL 8.4 and 9.7 LTS with XtraBackup, compiled from source with PGO and hardened |
| [`lotuswebagency/nginx-nodejs`](https://hub.docker.com/r/lotuswebagency/nginx-nodejs) — [source](https://github.com/LotusWebAgency/docker-images-nginx-nodejs) | Rootless Node.js runtime behind Nginx, with sanitized logs and optional Loki delivery |
| [`lotuswebagency/angie`](https://hub.docker.com/r/lotuswebagency/angie) — [source](https://github.com/LotusWebAgency/docker-images-angie) | Public-facing reverse proxy and TLS terminator: Angie, the nginx fork, with brotli, zstd and cache-purge |
| [`lotuswebagency/nginx`](https://hub.docker.com/r/lotuswebagency/nginx) — [source](https://github.com/LotusWebAgency/docker-images-nginx) | nginx mainline for static sites and SPAs behind that proxy |
| [`lotuswebagency/adminer`](https://hub.docker.com/r/lotuswebagency/adminer) — [source](https://github.com/LotusWebAgency/docker-images-adminer) | Adminer 6 with ten database drivers and native dumps and restores, for reaching the databases above |
| [`lotuswebagency/deploy`](https://hub.docker.com/r/lotuswebagency/deploy) — [source](https://github.com/LotusWebAgency/docker-images-deploy) | Docker CLI, buildx, compose, ssh, rsync and friends for CI and deploy jobs, with an sshd sidecar mode |
| [`lotuswebagency/postgres`](https://hub.docker.com/r/lotuswebagency/postgres) — [source](https://github.com/LotusWebAgency/docker-images-postgres) | Percona Server for PostgreSQL 19 compiled from source on Wolfi, with pgvector, pg_cron and pg_tde, a drop-in for the official image |

Built by [Lotus Web Agency](https://lotuswebagency.com) and [Vasilii Dementev](https://vasiliidementev.com).

## Maintainer

Built and maintained by [Vasilii Dementev](https://vasiliidementev.com) at
[Lotus Web Agency](https://lotuswebagency.com). These images are not a side
project — they are the base layer under the client and product systems we run,
which is why they are gated, tested and signed rather than pushed by hand.

Issues and pull requests:
[github.com/vdementev/adminer-docker](https://github.com/vdementev/adminer-docker).
Need this kind of infrastructure built or maintained for your own stack?
[lotuswebagency.com](https://lotuswebagency.com).

Packaging, the plugins under `app/adminer-plugins/` and the configuration in
this repository are MIT licensed — see [LICENSE](LICENSE). Adminer itself is
vendored from [adminer.org](https://www.adminer.org/) and keeps its own license
(Apache 2.0 or GPL 2), as do the upstream driver plugins.
