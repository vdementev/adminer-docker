# Support and lifecycle

**This image is deprecated.** It is replaced by
[`lotuswebagency/adminer`](https://hub.docker.com/r/lotuswebagency/adminer)
([source](https://github.com/LotusWebAgency/docker-images-adminer)). The December
2026 build is the last one. Every tag below stays pullable, but none of them
gets another rebuild: no base-image patches, no package updates, no upstream
releases. Move to the successor's tag of the same name; the legacy `mysql-*` tags have no successor. The
[migration notes](https://github.com/LotusWebAgency/docker-images-adminer#migrating-from-dementevadminer)
list what differs.

## Tags

Three flavors of the same Adminer build, each in two driver sets: every
database, or MySQL/MariaDB only. Pick by how you want it served.

| Tag | What it is |
|---|---|
| `latest`, `nginx` | nginx + php-fpm on `:8080`. The one to use unless you have a reason not to. |
| `standalone` | PHP's built-in server on `:8080`. No nginx, smallest moving parts. |
| `fpm` | Bare php-fpm on `:9000`, for an existing web server in front. |
| `mysql-only-nginx`, `mysql-only-standalone`, `mysql-only-fpm` | The same flavors, MySQL and MariaDB only. The lightest build. |
| `6.3.3-nginx`, `6.3-nginx`, `6.3.3-mysql-only-nginx`, … | Any of the above, pinned to an Adminer version. |
| `mysql-nginx`, `mysql-standalone`, `mysql-fpm` | Deprecated aliases. |

Version tags are read out of the image *after* it is built and tested, so a tag
can never claim an Adminer version the image does not contain.

Published for `linux/amd64` only — unlike the rest of the family, which is
multi-arch. If you need arm64, build from this repository;
`--build-arg WITH_ORACLE=false` drops the Oracle Instant Client, the heaviest
and least portable piece of the image.

## Deprecated tags

`mysql-nginx`, `mysql-standalone` and `mysql-fpm` date from when these images
carried only the MySQL build of Adminer. They now point at exactly the same
digests as the unprefixed tags, with every driver, and are kept so nothing
breaks. They are not carried over to the successor; move to
`nginx`, `standalone` or `fpm`, or to `mysql-only-*` if MySQL is all you need.

## What "supported" means

Nothing is supported here any more. The tags are kept pullable so existing deployments keep working, with the CVE and base-image state of the final build. Fixes, new upstream versions and support go to the successor.

## Pinning

```yaml
services:
  adminer:
    image: dementev/adminer:6.3-nginx@sha256:...
```

## Exposure

This is a database client with a login form. It is meant to sit behind
authentication you already have — a VPN, a proxy with SSO, an IP allowlist — not
on the public internet. The image sets `X-Robots-Tag`, turns off
`server_tokens`, and restricts `security.limit_extensions`, but none of that is
a substitute for not publishing it.

## Patch cadence

None. The December 2026 build is the last one, and the weekly rebuild is removed.

## Getting help

Support and issues go to the successor:
[github.com/LotusWebAgency/docker-images-adminer/issues](https://github.com/LotusWebAgency/docker-images-adminer/issues).
Security reports go through [SECURITY.md](SECURITY.md).
