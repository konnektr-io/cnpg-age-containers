ARG PG_MAJOR=17
ARG AGE_VERSION=1.6.0
ARG CNPG_VARIANT=standard-trixie

# Build stage: Install necessary development tools for compilation and installation
FROM ghcr.io/cloudnative-pg/postgresql:${PG_MAJOR}-${CNPG_VARIANT} AS build

ARG PG_MAJOR
ARG AGE_VERSION
ARG CNPG_VARIANT

USER root

RUN apt-get update \
    && apt-get install -y --no-install-recommends --no-install-suggests \
    bison \
    build-essential \
    flex \
    git \
    ca-certificates \
    postgresql-server-dev-${PG_MAJOR} \
    && rm -rf /var/lib/apt/lists/*

RUN git clone --branch release/PG$PG_MAJOR/$AGE_VERSION https://github.com/apache/age.git

WORKDIR /age

RUN make && make install

# --- AGE extension update-path scripts ------------------------------------
# The AGE release branch carries its update deltas at the repo root
# (age--1.6.0--1.7.0.sql, age--1.7.0--1.8.0.sql, ...) but only declares them
# as DATA on some branches, so `make install` cannot be relied on to place
# them in $SHAREDIR/extension. Install them explicitly: a database whose `age`
# extversion is older than this branch installs (pg_upgrade preserves
# extversion) can only move forward through these files, and AGE's own
# age_finish_pg_upgrade() ships inside age--1.7.0--1.8.0.sql.
# age--<ver>--y.y.y.sql is a placeholder template for a future release, never a
# real version - shipping it would advertise a bogus upgrade target.
RUN set -eux; \
    extdir="/usr/share/postgresql/$PG_MAJOR/extension"; \
    for f in $(find /age -maxdepth 1 -type f -name 'age--*--*.sql' ! -name 'age--*-y.y.y.sql'); do \
        install -m 644 "$f" "$extdir/"; \
    done; \
    cd "$extdir"; \
    ls -1 age.control age--*.sql > /age-extension-manifest.txt; \
    cat /age-extension-manifest.txt

# Final stage: Create a final image by copying the files created in the build stage
FROM ghcr.io/cloudnative-pg/postgresql:${PG_MAJOR}-${CNPG_VARIANT}

ARG PG_MAJOR
ARG AGE_VERSION
ARG CNPG_VARIANT

USER root

RUN echo "en_US.UTF-8 UTF-8" > /etc/locale.gen \
    && locale-gen \
    && update-locale LANG=en_US.UTF-8

ENV LANG=en_US.UTF-8
ENV LC_COLLATE=en_US.UTF-8
ENV LC_CTYPE=en_US.UTF-8

COPY --from=build /usr/lib/postgresql/$PG_MAJOR/lib/age.so /usr/lib/postgresql/$PG_MAJOR/lib/
COPY --from=build /usr/share/postgresql/$PG_MAJOR/extension/age.control /usr/share/postgresql/$PG_MAJOR/extension/
COPY --from=build /usr/share/postgresql/$PG_MAJOR/extension/age--*.sql /usr/share/postgresql/$PG_MAJOR/extension/
COPY --from=build /age-extension-manifest.txt /tmp/age-extension-manifest.txt

# Assert the image really carries every AGE extension file the build stage
# installed. A whitelisted COPY here silently dropped the update-path scripts
# once: nothing fails until a pg_upgrade'd database cannot run
# ALTER EXTENSION age UPDATE, so catch it at build time instead.
RUN set -eux; \
    extdir="/usr/share/postgresql/$PG_MAJOR/extension"; \
    grep -qx "default_version = '$AGE_VERSION'" "$extdir/age.control"; \
    while read -r f; do \
        test -f "$extdir/$f" || { echo "ERROR: image is missing AGE extension file $extdir/$f"; exit 1; }; \
    done < /tmp/age-extension-manifest.txt; \
    rm -f /tmp/age-extension-manifest.txt; \
    ls -l "$extdir"/age*

# Create the plugins directory and a symlink to allow non-superusers to load the Apache AGE library
RUN mkdir -p /usr/lib/postgresql/$PG_MAJOR/lib/plugins && ln -s /usr/lib/postgresql/$PG_MAJOR/lib/age.so /usr/lib/postgresql/$PG_MAJOR/lib/plugins/age.so

# Pull in the latest Debian trixie security updates at build time so the image
# does not carry known base-OS CVEs (openssl, glibc, systemd, ...) between
# upstream CloudNativePG base rebuilds.
RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get upgrade -y --no-install-recommends \
    && rm -rf /var/lib/apt/lists/*

USER 26