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

### Upgrading the AGE extension across a `pg_upgrade`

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

Where upstream ships no delta for a row (`16-1.5.0`, `17-1.6.0`, `18-1.7.0`),
there is no cross-version path on that image by construction; cross-major AGE
upgrades go through `18-1.8.0`, which carries the whole `1.6.0 → 1.8.0` chain.

**Verify per digest, not per tag.** A cluster keeps running the image its digest
names, so an older `16-1.6.0-standard-trixie` build does not gain
`age--1.5.0--1.6.0.sql` by the tag moving underneath it — the rebuild has to reach
the cluster. These are the immutable builds the update-path fix produced:

| Image row | Immutable tag | Digest | Update-path scripts |
| --------- | ------------- | ------ | ------------------- |
| `age` 18-1.8.0-standard-trixie | `18-1.8.0-standard-trixie-6a4f645` | `sha256:26b10200…` | `1.6.0→1.7.0`, `1.7.0→1.8.0` |
| `age` 18-1.8.0-standard-trixie | `18-1.8.0-standard-trixie-f020bf8` | `sha256:561bdfe4…` | the same two deltas |
| `age` 16-1.6.0-standard-trixie | `16-1.6.0-standard-trixie-6a4f645` | `sha256:76b2a0c5…` | `1.5.0→1.6.0` |
| `age-pgvector` 18-1.8.0-standard-trixie | `18-1.8.0-standard-trixie-6a4f645` | `sha256:8b4e3ddb…` | `1.6.0→1.7.0`, `1.7.0→1.8.0` |
| `age-pgvector` 16-1.6.0-standard-trixie | `16-1.6.0-standard-trixie-6a4f645` | `sha256:db041d10…` | `1.5.0→1.6.0` |

The canonical tags cannot serve as that record: they are re-pushed by every build of
`main` — a Dockerfile or matrix change, and the weekly rebuild in
`.github/workflows/build.yml` — so one tag names a different image over time (two builds
of this repo already differ for the same rows: `age:18-1.8.0-standard-trixie` was
`sha256:26b10200…` and then `sha256:d160546b…`). Resolve the newest `<row>-<short-sha>`
tag for your own rollout instead of reusing a digest from this table.

#### The sequence (verified 1.6.0 on PG16 → 1.8.0 on PG18)

Shipping the deltas is necessary but not sufficient — `pg_upgrade` also refuses
the cluster while `ag_graph.namespace` is `regnamespace`:

```
Checking for reg* data types in user tables   failed check: ...
Your installation contains one of the reg* data types in user tables.
```

AGE's `age_prepare_pg_upgrade()` / `age_finish_pg_upgrade()` handle that, but
they are created by `age--1.7.0--1.8.0.sql` — i.e. only on the **target** image.
A cluster older than 1.7.0 has to borrow the prepare helper first. It is plain
`plpgsql` and only touches `ag_graph` / `ag_label` / `ag_graph_namespace_index`,
all of which have the same shape at 1.6.0, so this works:

```console
# 1. on the OLD cluster, as the superuser, for every database that has AGE
#    (extract the three helper functions from the TARGET image's delta)
$ awk '/^CREATE FUNCTION ag_catalog\.age_(prepare|finish|revert)_pg_upgrade/{p=1} p{print} p&&/^\$function\$;/{p=0}' \
      /path/to/target/18/extension/age--1.7.0--1.8.0.sql > /tmp/age_pg_upgrade_functions.sql
$ psql -f /tmp/age_pg_upgrade_functions.sql
$ psql -c "SELECT ag_catalog.age_prepare_pg_upgrade();"
$ psql -c "DROP FUNCTION ag_catalog.age_prepare_pg_upgrade(),
                     ag_catalog.age_finish_pg_upgrade(),
                     ag_catalog.age_revert_pg_upgrade_changes();"
```

Dropping them again is not cosmetic: the delta uses `CREATE FUNCTION`, so a
leftover definition aborts the whole update with

```
ERROR:  function "age_prepare_pg_upgrade" already exists with same argument types
CONTEXT:  ... extension script file "age--1.7.0--1.8.0.sql", near line 33
```

The update is a single transaction, so nothing is half-applied and
`extversion` stays put — but nothing moves either. What has to survive is the
*state* prepare leaves behind (`ag_graph.namespace` as `oid` plus the
`_age_pg_upgrade_backup` table), not the function.

```console
# 2. run pg_upgrade with the new image (CNPG does this for an in-place major
#    upgrade); it emits update_extensions.sql containing:
#        ALTER EXTENSION "age" UPDATE;

# 3. on the NEW cluster
$ psql -c "SELECT extversion FROM pg_extension WHERE extname = 'age';"  -- 1.6.0, preserved
$ psql -c "ALTER EXTENSION age UPDATE TO '1.8.0';"   -- walks 1.6.0 → 1.7.0 → 1.8.0
$ psql -c "SELECT ag_catalog.age_finish_pg_upgrade();"
```

`age_finish_pg_upgrade()` stays a manual step even though CNPG's post-upgrade
hook (`psql -f $PGDATA/update_extensions.sql`) already ran the `ALTER
EXTENSION`: the hook moves the *version*, while the namespace OIDs are remapped
by name through the backup table, which `pg_upgrade` cannot do. Verified on a
throwaway cluster: `graphid 16984 → 16403` consistently across `ag_graph` and
every `ag_label`, vertex/edge counts and properties unchanged, Cypher reads and
writes working afterwards, `age_match_vle_terminal_edge` gone (the 1.8.0 delta
drops the retired VLE entry points).

**Prepare before the upgrade, not after.** With the deltas present,
`ALTER EXTENSION age UPDATE` now *succeeds* on an unprepared cluster instead of
erroring — which leaves a 1.8.0 catalog holding stale namespace OIDs, a far
quieter failure than the old "no update path" error. `age_finish_pg_upgrade()`
refuses to run without the backup table (`Backup table
public._age_pg_upgrade_backup not found`), which is the tell that prepare was
skipped.

#### If the upgraded cluster will not start: `could not locate a valid checkpoint record`

The upgrade job can finish `Complete` and still leave a data directory the
instance cannot start. The instance crash-loops, the cluster sits in `Waiting for
the instances to become active`, and nothing recovers on its own:

```
could not read from WAL segment 0000000100000000000000C8, LSN 0/C8000000, offset 0: read 0 of 8192
invalid checkpoint record
PANIC:  could not locate a valid checkpoint record at 0/C8000028
startup process (PID 28) was terminated by signal 6: Aborted
```

`pg_controldata` then reports a cleanly shut-down cluster whose checkpoint sits in
a segment that is zero bytes:

```
Database cluster state:               shut down
Latest checkpoint location:           0/C8000028
Latest checkpoint's REDO WAL file:    0000000100000000000000C8

pg_wal/0000000100000000000000C8          0
```

Read that as **the control file is complete and the WAL is not**. `shut down`
means no crash recovery is attempted: the server goes straight to the checkpoint
record the control file names, reads that segment from offset 0, gets EOF, and
PANICs. Two details identify the state:

- `read 0 of 8192, offset 0` is EOF at the very start of the segment — the file is
  empty, not corrupt-but-populated (which fails differently).
- a checkpoint location ending in `0028` (40 bytes into the segment) is where
  `pg_resetwal` places the checkpoint it generates, so the control file is
  `pg_resetwal`'s own output rather than a checkpoint written by a running server.

**This is not AGE and not the upgrade script.** Reproduced on
`age-pgvector:18-1.8.0-standard-trixie-6a4f645` (`sha256:8b4e3ddb…`, PG 18.7): a
fresh `initdb`, one table with 1000 rows, `pg_ctl stop -m fast`, then
`truncate -s 0` on the segment `pg_controldata` named — the four lines above came
back verbatim, with `0/1C38638` in place of `0/C8000028`. Nothing else has to have
gone wrong.

Where the loss comes from, in this flow:

- **`pg_resetwal` itself, at the end of `pg_upgrade`.** The last thing `pg_upgrade`
  does is set the new cluster's next XID / OID / epoch, by running `pg_resetwal -f`
  five times (`-u`, `-x`, `-e`, `-c`, `-O`/`-m`, and finally
  `-l 00000001<nextxlogfile+8>` for "Resetting WAL archives"). Each run commits
  `state = DB_SHUTDOWNED` with the checkpoint pointed one segment past the newest
  existing one — **fsynced** — then deletes every WAL segment (and its
  `archive_status`), and only then creates that one segment: long page header, the
  checkpoint record at offset 40, a zero fill to the full segment size, `fsync` of
  the file, and **no `fsync` of the `pg_wal` directory**. The control file is
  durable before the segment it names exists, so that segment's durability is the
  only thing holding the pair together. The order is identical on PG 16, 17 and 18,
  so this is not a regression in the target major.
- **A storage layer that loses the newest fsynced file.** Anything dropping the
  writes of a just-created 16 MB segment while the (separate, 8 KB, fsynced first)
  control file survives produces the identical signature: a node eviction in a
  memory-pressure window, or a volume whose caching mode does not honour `fsync`.
  Empty WAL files and this same PANIC are a known symptom of such storage outside
  `pg_upgrade` too (cloudnative-pg#3680).

**Recovery: `pg_resetwal -f`, not a restore.** Everything `pg_upgrade` moved was
fsynced; what is missing is only the WAL written afterwards, which holds no user
data. Free the directory without deleting the PVC (hibernation keeps the PVCs —
do not scale the cluster, it has no zero-instance state), then run the reset from a
helper pod on the instance's node:

```bash
kubectl annotate cluster <cluster-name> --overwrite cnpg.io/hibernation=on
# helper pod: imageName of the SAME major, runAsUser/runAsGroup 26, fsGroup 26,
#             the instance's PVC mounted (e.g. at /pgdata)

# the PG binaries are not on PATH in these images — use the target major's dir
/usr/lib/postgresql/18/bin/pg_resetwal -f -D /pgdata
# -> Write-ahead log reset   (checkpoint moves to the start of the next segment)

kubectl annotate cluster <cluster-name> --overwrite cnpg.io/hibernation=off
```

Measured on the repro above: `pg_resetwal -f` moved the checkpoint
`0/1C38638 → 0/2000028` (start of the next segment, offset 40 again), the server
started, and both databases and all 1000 rows were intact.

Then finish the AGE upgrade as usual — `ALTER EXTENSION age UPDATE TO '<target>'`
and `SELECT ag_catalog.age_finish_pg_upgrade()` — and compare `ag_graph` /
`ag_label` and vertex/edge counts against the pre-upgrade baseline.

**CNPG will not repair or roll back this state.** Once
`status.pgDataImageInfo.majorVersion` is the new major, the operator sees no major
upgrade to run, and `MajorUpgradeRollback` only fires when the *requested* major
drops back — which would have nothing to start from anyway, because link-mode
`pg_upgrade` has already emptied the source major's directory. Keep the source
major in the `ClusterImageCatalog` only until the switch-over, treat the window
between the job finishing and the first healthy start as the point of no return,
and take a base backup before switching majors so a rollback is a restore rather
than a directory that no longer exists.

#### What shipping the deltas does *not* change

Measured on `18-1.8.0`:

| check | result |
| --- | --- |
| `pg_available_extension_versions` | only `1.8.0` — the deltas add update *paths*, not installable versions |
| `CREATE EXTENSION age VERSION '1.6.0'` | still fails (`has no installation script nor update path for version "1.6.0"`) |
| `default_version` / `CREATE EXTENSION age` | `1.8.0`, unchanged |
| `ALTER EXTENSION age UPDATE` on a fresh `1.8.0` database | `NOTICE: version "1.8.0" ... already installed` — the CNPG hook stays a no-op |
| image contents | still exactly one `age.so`; the deltas are SQL text, +46,540 bytes |
| `age--<ver>--y.y.y.sql` placeholder | not shipped, so no bogus `y.y.y` version appears |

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
