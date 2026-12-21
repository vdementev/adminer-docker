# Adminer 6 — every database driver, native parallel dumps

> **Deprecated.** This image is replaced by
> [`lotuswebagency/adminer`](https://hub.docker.com/r/lotuswebagency/adminer)
> ([source](https://github.com/LotusWebAgency/docker-images-adminer)). The December
> 2026 build is the last one: after it, no tag here gets another base-image,
> package or upstream update, and existing tags stay pullable as they are.
> Every tag has a same-named successor: `dementev/adminer:nginx` becomes `lotuswebagency/adminer:nginx`, and likewise `latest`, `standalone`, `fpm`, `mysql-only-*` and the version-pinned tags (the legacy `mysql-*` tags have no successor).
> Migration notes: [Migrating from `dementev/adminer`](https://github.com/LotusWebAgency/docker-images-adminer#migrating-from-dementevadminer).

Adminer 6 packaged with the drivers and client binaries it actually needs:
MySQL, MariaDB, PostgreSQL, SQLite, MS SQL, Oracle, MongoDB, ClickHouse,
Elasticsearch, Redis and SimpleDB, all from one image.

Dumps and restores shell out to the native clients instead of crawling
through PHP row by row, and the worker pools size themselves to whatever
CPU the container was given.

## Tags

| Tag | Description |
|---|---|
| `latest`, `nginx` | nginx + php-fpm on port 8080. **Recommended.** |
| `standalone` | PHP's built-in server on port 8080. One process tree, no nginx. |
| `fpm` | Bare php-fpm on port 9000, for an existing web server. |
| `mysql-only-nginx`, `mysql-only-standalone`, `mysql-only-fpm` | MySQL and MariaDB only — the lightest build. |
| `6.3.3-nginx`, `6.3-nginx`, `6.3.3-mysql-only-nginx`, … | The same tags pinned to an Adminer version. |

Version tags are read out of the image *after* it is built and tested, so a tag
can never claim an Adminer version the image does not contain.

`mysql-nginx`, `mysql-standalone` and `mysql-fpm` still resolve to the same
digests as the full images — despite the name they carry every driver — and
they'll be dropped once nobody pulls them. The MySQL-only build is
`mysql-only-*`.

`linux/amd64` only. SBOM, max-mode build provenance and a Cosign keyless
signature on every published digest. The December 2026 build is the last.

> Adminer is a database client with a login form. Bind it to loopback or put it
> behind the authentication you already have — a VPN, a proxy with SSO, an IP
> allowlist. Don't publish it.

## Quick start

```bash
docker run -d -p 127.0.0.1:8080:8080 dementev/adminer
```

```yaml
services:
  adminer:
    image: dementev/adminer
    ports: ["127.0.0.1:8080:8080"]
    networks: [database]
```

## Databases

| Database | Driver | Provided by |
|---|---|---|
| MySQL, MariaDB | built in | ext-mysqli, ext-pdo_mysql |
| PostgreSQL, CockroachDB | built in | ext-pgsql, ext-pdo_pgsql |
| SQLite | built in | ext-sqlite3, ext-pdo_sqlite |
| MS SQL | built in | ext-pdo_dblib (FreeTDS) |
| Oracle (beta) | built in | ext-oci8 |
| MongoDB | driver plugin | ext-mongodb |
| ClickHouse | driver plugin | HTTP |
| Elasticsearch, OpenSearch | driver plugin | HTTP |
| Redis, KeyDB | driver plugin | sockets |
| Amazon SimpleDB | driver plugin | HTTP |

Firebird is the one Adminer driver missing: since 6.2 it needs pdo_firebird,
and Wolfi packages no Firebird client library to build it against.

MS SQL goes through pdo_dblib and FreeTDS: Microsoft's sqlsrv extensions need
its ODBC driver, which links OpenSSL 3, and the base carries only OpenSSL 4.

The Oracle Instant Client is a sizeable chunk of the image. Building from
source with `--build-arg WITH_ORACLE=false` drops it along with ext-oci8.

## MySQL-only build

The `mysql-only-*` tags carry upstream's MySQL-only Adminer and nothing on top
of the base for other databases: no driver plugins, no FreeTDS, no Oracle
Instant Client, no MongoDB extension. Same dump modes, Fast Restore, tuning and
flavors as the full build.

## Faster dumps and restores

The export page grows extra output modes, all of which keep the data out of
PHP's row-by-row loop:

- **mysqldump → zstd** and **pg_dump → zstd** — the native client piped
  straight into `zstd -T0`. An order of magnitude quicker than Adminer's own
  dump on a large database. Each one only appears on its own driver.
- **gzip (pigz)** and **Zstandard (zstd CLI)**, on every driver — Adminer
  generates the dump, the CLI compressor uses all cores instead of PHP's
  single-threaded zlib.

**Fast Restore** in the sidebar takes an uploaded `.sql`, `.sql.gz` or
`.sql.zst` and pipes it into `mysql` or `psql`. The PostgreSQL side runs in a
single transaction with `ON_ERROR_STOP`, so a bad dump rolls back instead of
leaving half a database behind.

The PostgreSQL client is version 18, which dumps every server back to 9.2.

## Tuning

The entrypoint reads the container's CPU allowance — cgroup quota included,
so `--cpus=2` is respected rather than the host's core count — and sizes the
worker pools from it. Everything it picks can be overridden:

| Variable | Default | Applies to |
|---|---|---|
| `PHP_FPM_PM` | `dynamic` | nginx, fpm |
| `PHP_FPM_MAX_CHILDREN` | `cpus × 4`, clamped 8–64 | nginx, fpm |
| `PHP_FPM_START_SERVERS` | `max_children / 4` | nginx, fpm |
| `PHP_FPM_MIN_SPARE_SERVERS` | `max_children / 8` | nginx, fpm |
| `PHP_FPM_MAX_SPARE_SERVERS` | `max_children / 2` | nginx, fpm |
| `PHP_FPM_MAX_REQUESTS` | `1000` | nginx, fpm |
| `PHP_CLI_SERVER_WORKERS` | `cpus`, clamped 4–32 | standalone |
| `ADMINER_PORT` | `8080` | standalone |
| `MONGO_AUTH_SOURCE` | — | the MongoDB driver |

## What's inside

- **[`lotuswebagency/php`](https://hub.docker.com/r/lotuswebagency/php)** `8.5-fpm` / `8.5-cli`: PHP 8.5 compiled from source with PGO on Wolfi (glibc).
- Adminer 6 (the full build), plugins for parallel dumps, fast restore and a
  dark-mode switcher.
- Client binaries: `mysql`, `mysqldump` (MariaDB client), `psql`, `pg_dump`,
  `sqlite3`, `zstd`, `pigz`. The MySQL-only build has no `sqlite3`.
- Runs as **www-data**, `tini` as PID 1, healthcheck on every flavor.
- `server_tokens off`, `X-Robots-Tag` on every response, `open_basedir`
  confined to what the app and the clients actually touch.
- nginx serves HTML, CSS and JS with **gzip**. The export content types are
  not in its list, so a dump is never compressed twice or buffered on its way
  out.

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

[SECURITY.md](https://github.com/vdementev/adminer-docker/blob/main/SECURITY.md) is the reporting channel and the response
targets; [SUPPORT.md](https://github.com/vdementev/adminer-docker/blob/main/SUPPORT.md) covers tag lifecycle, pinning and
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

Packaging, the bundled plugins and the configuration are MIT licensed — see
[LICENSE](https://github.com/vdementev/adminer-docker/blob/main/LICENSE).
Adminer itself is vendored from [adminer.org](https://www.adminer.org/) and
keeps its own license (Apache 2.0 or GPL 2), as do the upstream driver plugins.
