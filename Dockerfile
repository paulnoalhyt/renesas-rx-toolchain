# Build environment for the GNURX toolchain.
#
# Debian bookworm (glibc 2.36) image. GDB links against bookworm's
# libpython3.11.
FROM debian:bookworm

RUN apt-get update && apt-get install -y --no-install-recommends \
        build-essential bison flex texinfo m4 \
        curl ca-certificates xz-utils bzip2 file \
        zlib1g-dev libexpat1-dev libgmp-dev libmpfr-dev libncurses-dev \
        python3 python3-dev \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /work
COPY build.sh sources.txt /work/
COPY reference /work/reference
COPY scripts /work/scripts

# Mount a directory on /out to receive the toolchain tarball and the sources.
# Optional mounts: /cache to reuse source downloads; /work/build and
# /opt/rbs/toolchain to resume a failed build or continue it in another
# container (see build.sh). Arguments to `docker run` select build stages.
ENTRYPOINT ["/work/build.sh"]
