# Apache AGE Container Images for CloudNativePG (CNPG)

Lightweight container images that add the **Apache AGE** graph extension onto
[CloudNativePG](https://cloudnative-pg.io/) base PostgreSQL images.

Use them to run property graph workloads side-by-side with standard relational
SQL in Kubernetes clusters managed by CloudNativePG.

## Image variants

Five image variants are published for each matrix entry:

| Image                            | File                                        | Extensions included                                                |
| -------------------------------- | ------------------------------------------- | ------------------------------------------------------------------ |
| `age`                            | `Dockerfile`                                | AGE, pgvector (pgvector inherited from the base image)             |
| `age-pgvector`                   | `Dockerfile.age-pgvector`                   | AGE, pgvector (pgvector inherited from the base image)             |
| `age-pgvector-postgis`           | `Dockerfile.age-pgvector-postgis`           | AGE, pgvector, PostGIS                                             |
| `age-pgvector-timescale`         | `Dockerfile.age-pgvector-timescale`         | AGE, pgvector, TimescaleDB (when `timescale_version` set)          |
| `age-pgvector-postgis-timescale` | `Dockerfile.age-pgvector-postgis-timescale` | AGE, pgvector, PostGIS, TimescaleDB (when `timescale_version` set) |

### Where pgvector comes from

The CloudNativePG base images already ship pgvector — `postgresql:<pg>-standard-<os>`
and `postgis:<pg>-<postgis>-standard-<os>` both provide it (0.8.7 at the time of
writing). The Dockerfiles no longer install it: `apt-get install
postgresql-<pg>-pgvector` on such a base resolves to the package the base already
carries (CloudNativePG builds those images from the same PGDG repository), so the
step was a no-op that only gave the version a second, build-time source of truth.
It also made the images look *older* than a freshly rebuilt base: the published
`*-1.7.0-*` images carry `vector` 0.8.6 because that is what the base shipped when
they were built, not because anything downgraded them. pgvector's version is now
owned by the base image, so a rebuild tracks whatever CloudNativePG ships.

Each `age-pgvector*` Dockerfile asserts the base still ships the extension
(`test -f .../extension/vector.control`), so an upstream base-image change fails the
build instead of publishing an image whose name promises pgvector it does not have.

Consequently **`age` and `age-pgvector` contain the same extensions**; `age` is
kept published for backwards compatibility so existing pins keep resolving. Prefer
`age-pgvector*` in new deployments — the name states the requirement.

If you build with a base variant that does *not* carry pgvector (e.g. setting
`CNPG_VARIANT=minimal-trixie`), pgvector will be missing from the resulting image;
only the `standard-*` variants in the build matrix below are covered.

### Upgrading an existing database

Rebuilding these images changes the pgvector release inside them: the current
base image provides **0.8.7**, while the images published before the apt step was
removed carried **0.8.6**. The library travels with the image, but a database's
*extension* version is fixed when the extension is created, so an existing
database keeps the version it was instantiated with — even after its pods have
been rolled onto the rebuilt image.

After a cluster runs on a rebuilt image, check the application database:

```sql
SELECT extversion FROM pg_extension WHERE extname = 'vector';               -- installed
SELECT default_version FROM pg_available_extensions WHERE name = 'vector';  -- shipped by the image
```

If they differ, upgrade the extension in place:

```sql
ALTER EXTENSION vector UPDATE;
```

Verified on a database created by `age-pgvector:18-1.7.0-standard-trixie`
(pgvector 0.8.6) and then served by `postgresql:18-standard-trixie` (0.8.7):

- before the update the check reported `installed = 0.8.6`, `image ships = 0.8.7`;
  queries and an existing HNSW index kept working (the newer library is backward
  compatible with the older SQL objects);
- `ALTER EXTENSION vector UPDATE` moved it to 0.8.7 — same query results, same
  index plan, index still valid (`indisvalid = 1`), no table or index rebuild;
- running it again is a no-op (`NOTICE: version "0.8.7" of extension "vector" is
  already installed`), so it is safe to script.

New clusters need nothing: `CREATE EXTENSION vector` in the bootstrap SQL creates
the version the image ships.

Run the update per database that has pgvector (for the Konnektr Graph: the
application database), as the owner of the extension — the bootstrap superuser
(`postgres`), not the application user.

### Upgrading the AGE extension after a `pg_upgrade`

`pg_upgrade` copies `pg_extension` rows verbatim, so a database keeps the `age`
**extversion** it was created with while the image now carries a newer AGE
library. PostgreSQL does not guess: unless the image ships AGE's *update-path*
scripts (`age--<from>--<to>.sql`), reaching the image's version fails:

```
ERROR:  extension "age" has no update path from version "1.6.0" to version "1.8.0"
```

Every image therefore installs the update deltas its AGE release branch
publishes, next to `age.control` and the branch's own install script:

| Image row  | Update-path scripts shipped                        |
| ---------- | -------------------------------------------------- |
| `16-1.5.0` | — (upstream publishes none on `release/PG16/1.5.0`) |
| `16-1.6.0` | `age--1.5.0--1.6.0.sql`                            |
| `17-1.6.0` | — (upstream publishes none on `release/PG17/1.6.0`) |
| `18-1.7.0` | — (upstream publishes none on `release/PG18/1.7.0`) |
| `18-1.8.0` | `age--1.6.0--1.7.0.sql`, `age--1.7.0--1.8.0.sql`   |

A `1.6.0` database moved onto `18-1.8.0` therefore upgrades in one statement —
PostgreSQL walks `1.6.0 → 1.7.0 → 1.8.0` inside a single transaction:

```sql
-- as the extension owner (the superuser), per database that has AGE
SELECT extversion FROM pg_extension WHERE extname = 'age';   -- 1.6.0
ALTER EXTENSION age UPDATE TO '1.8.0';
```

`age--1.7.0--1.8.0.sql` also creates AGE's own post-upgrade helpers, which are
the supported way to remap the OIDs that `pg_upgrade` reassigns:

```sql
SELECT ag_catalog.age_finish_pg_upgrade();
```

Run that after the `ALTER EXTENSION`, before relying on any graph: the graph
catalog stores `ag_graph.namespace` as an OID and Cypher reads that OID
directly. CNPG's own post-upgrade hook (`psql -f $PGDATA/update_extensions.sql`)
runs `ALTER EXTENSION ... UPDATE` for every extension in the database, so it
moves `age` along the same path — the deltas only have to be present, which the
build-time assertion in the Dockerfiles now guarantees.

Where upstream ships no delta for a row (`16-1.5.0`, `17-1.6.0`, `18-1.7.0`),
there is no cross-version path on that image by construction; cross-major AGE
upgrades go through `18-1.8.0`, which carries the whole `1.6.0 → 1.8.0` chain.

## Image tags

Current build matrix (see workflow in `.github/workflows/build.yml`):

### `age` and `age-pgvector`

| PostgreSQL | AGE version(s) | Variants                               |
| ---------- | -------------- | -------------------------------------- |
| 16         | 1.5.0, 1.6.0   | `standard-bookworm`, `standard-trixie` |
| 17         | 1.6.0          | `standard-bookworm`, `standard-trixie` |
| 18         | 1.7.0          | `standard-trixie`                      |
| 18         | 1.8.0          | `standard-trixie`                      |

Each row publishes three tag forms:

- `ghcr.io/<owner>/age:<pg_major>-<age_version>-<variant>` — fully qualified
- `ghcr.io/<owner>/age:<pg_major>-<age_version>` — short tag (only for `standard-trixie`)
- `ghcr.io/<owner>/age:<pg_major>-<age_version>-<variant>-<short-sha>` — **immutable**,
  built from the source revision (`sha` tag type, short form)

The canonical tags are re-pushed by every build of `main`, so they always point
at the newest image for that row. The sha-suffixed tag never moves: pin it when
an image has to be rolled out deliberately (e.g. the AGE update-path fix) and
you want a handle that a later rebuild cannot repoint. The same three forms are
published for `age-pgvector`, `age-pgvector-timescale` (variant-qualified) and
`age-pgvector-postgis`, `age-pgvector-postgis-timescale` (no variant, so
`<pg_major>-<age_version>-<short-sha>`).

Example for **age** (same pattern for **age-pgvector**):

```
ghcr.io/konnektr-io/age:16-1.5.0-standard-bookworm
ghcr.io/konnektr-io/age:16-1.5.0-standard-trixie
ghcr.io/konnektr-io/age:16-1.5.0         (short, standard-trixie only)
ghcr.io/konnektr-io/age:16-1.6.0-standard-bookworm
ghcr.io/konnektr-io/age:16-1.6.0-standard-trixie
ghcr.io/konnektr-io/age:16-1.6.0         (short)
ghcr.io/konnektr-io/age:17-1.6.0-standard-bookworm
ghcr.io/konnektr-io/age:17-1.6.0-standard-trixie
ghcr.io/konnektr-io/age:17-1.6.0         (short)
ghcr.io/konnektr-io/age:18-1.7.0-standard-trixie
ghcr.io/konnektr-io/age:18-1.7.0         (short)
ghcr.io/konnektr-io/age:18-1.8.0-standard-trixie
ghcr.io/konnektr-io/age:18-1.8.0         (short)
```

### `age-pgvector-postgis`

| PostgreSQL | AGE version(s) |
| ---------- | -------------- |
| 16         | 1.5.0          |
| 16         | 1.6.0          |
| 17         | 1.6.0          |
| 18         | 1.7.0          |
| 18         | 1.8.0          |

Tags: `ghcr.io/<owner>/age-pgvector-postgis:<pg_major>-<age_version>`

```
ghcr.io/konnektr-io/age-pgvector-postgis:16-1.5.0
ghcr.io/konnektr-io/age-pgvector-postgis:16-1.6.0
ghcr.io/konnektr-io/age-pgvector-postgis:17-1.6.0
ghcr.io/konnektr-io/age-pgvector-postgis:18-1.7.0
ghcr.io/konnektr-io/age-pgvector-postgis:18-1.8.0
```

### `age-pgvector-timescale` (TimescaleDB)

| PostgreSQL | AGE version | Variant           | TimescaleDB |
| ---------- | ----------- | ----------------- | ----------- |
| 17         | 1.6.0       | `standard-trixie` | 2.24.0      |

Tags: `ghcr.io/<owner>/age-pgvector-timescale:<pg_major>-<age_version>-<variant>`

```
ghcr.io/konnektr-io/age-pgvector-timescale:17-1.6.0-standard-trixie
```

### `age-pgvector-postgis-timescale` (PostGIS + TimescaleDB)

| PostgreSQL | AGE version | TimescaleDB |
| ---------- | ----------- | ----------- |
| 17         | 1.6.0       | 2.24.0      |
| 18         | 1.7.0       | 2.25.1      |
| 18         | 1.8.0       | 2.30.1      |

Tags: `ghcr.io/<owner>/age-pgvector-postgis-timescale:<pg_major>-<age_version>`

```
ghcr.io/konnektr-io/age-pgvector-postgis-timescale:17-1.6.0
ghcr.io/konnektr-io/age-pgvector-postgis-timescale:18-1.7.0
ghcr.io/konnektr-io/age-pgvector-postgis-timescale:18-1.8.0
```

## Using with CloudNativePG

Two common approaches:

### 1. Directly reference the image

```yaml
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: age-demo
spec:
  imageName: ghcr.io/konnektr-io/age:16-1.6.0-standard-trixie
  instances: 1
  bootstrap:
    initdb:
      postInitTemplateSQL:
        - CREATE EXTENSION age;
        - GRANT SELECT ON ag_catalog.ag_graph TO app;
        - GRANT USAGE ON SCHEMA ag_catalog TO app;
        - ALTER USER app REPLICATION;
        - CREATE PUBLICATION age_pub FOR ALL TABLES;
        - SELECT * FROM pg_create_logical_replication_slot('age_slot', 'pgoutput');
  storage:
    size: 2Gi
```

### 2. Via a ClusterImageCatalog (recommended for multiple clusters)

Create a `ClusterImageCatalog` (example—adjust to your org/versions):

```yaml
apiVersion: postgresql.cnpg.io/v1
kind: ClusterImageCatalog
metadata:
  name: age
spec:
  images:
    - major: 16
      image: ghcr.io/konnektr-io/age:16-1.6.0-standard-trixie
    - major: 17
      image: ghcr.io/konnektr-io/age:17-1.6.0-standard-trixie
    - major: 18
      image: ghcr.io/konnektr-io/age:18-1.8.0-standard-trixie
```

Then in your `Cluster` use:

```yaml
imageCatalogRef:
  apiGroup: postgresql.cnpg.io
  kind: ClusterImageCatalog
  name: age
  major: 18
```

## Quick AGE usage

After the cluster is ready:

```bash
kubectl exec -ti age-demo-1 -- psql app -c "CREATE EXTENSION IF NOT EXISTS age; LOAD 'age'; SET search_path = ag_catalog,\"$user\",public; SELECT create_graph('g');"
kubectl exec -ti age-demo-1 -- psql app -c "SELECT * FROM create_vlabel('g', 'Person');"
kubectl exec -ti age-demo-1 -- psql app -c "SELECT * FROM cypher('g', $$ CREATE (n:Person {name:'Alice'}) RETURN n $$) AS (n agtype);"
kubectl exec -ti age-demo-1 -- psql app -c "SELECT * FROM cypher('g', $$ MATCH (n:Person) RETURN n.name $$) AS (name text);"
```

## Building locally

You can reproduce the build for a given combination:

```bash
# Base AGE image
docker build \
  --build-arg PG_MAJOR=16 \
  --build-arg AGE_VERSION=1.6.0 \
  --build-arg CNPG_VARIANT=standard-trixie \
  -t age:16-1.6.0-standard-trixie .

# AGE + pgvector
docker build -f Dockerfile.age-pgvector \
  --build-arg PG_MAJOR=16 \
  --build-arg AGE_VERSION=1.6.0 \
  --build-arg CNPG_VARIANT=standard-trixie \
  -t age-pgvector:16-1.6.0-standard-trixie .

# AGE + pgvector + PostGIS
docker build -f Dockerfile.age-pgvector-postgis \
  --build-arg PG_MAJOR=16 \
  --build-arg AGE_VERSION=1.6.0 \
  --build-arg CNPG_POSTGIS_VARIANT=3-standard-trixie \
  -t age-pgvector-postgis:16-1.6.0 .

# AGE + pgvector + TimescaleDB
docker build -f Dockerfile.age-pgvector-timescale \
  --build-arg PG_MAJOR=17 \
  --build-arg AGE_VERSION=1.6.0 \
  --build-arg CNPG_VARIANT=standard-trixie \
  --build-arg TIMESCALE_VERSION_ARG=2.24.0 \
  -t age-pgvector-timescale:17-1.6.0-standard-trixie .

# AGE + pgvector + PostGIS + TimescaleDB
docker build -f Dockerfile.age-pgvector-postgis-timescale \
  --build-arg PG_MAJOR=18 \
  --build-arg AGE_VERSION=1.8.0 \
  --build-arg CNPG_POSTGIS_VARIANT=3-standard-trixie \
  --build-arg TIMESCALE_VERSION_ARG=2.30.1 \
  -t age-pgvector-postgis-timescale:18-1.8.0 .
```

## CI / Publishing

Automated builds run via GitHub Actions on pushes to `main` or manual dispatch.
See `.github/workflows/build.yml`. Each matrix entry is built and pushed with
OCI image labels (title, description, source, revision, license).
