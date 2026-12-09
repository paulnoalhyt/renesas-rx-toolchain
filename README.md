# GNU toolchain for Renesas RX (GNURX), built from source

This repo builds the GNU toolchain for Renesas RX from the
[GNURX sources that Renesas publishes](https://llvm-gcc-renesas.com/rx/rx-latest-source-code/)
and publishes the result as GitHub releases.

This is an independent build, not a Renesas product. Renesas's
own prebuilt toolchain and support are at <https://llvm-gcc-renesas.com>.

## What's in a release

| File | Contents |
| --- | --- |
| `gcc-14.2.0.202607-gnurx-elf-x86_64-linux.tar.xz` | toolchain for x86-64 Linux hosts |
| `gcc-14.2.0.202607-gnurx-elf-aarch64-linux.tar.xz` | toolchain for arm64 Linux hosts |
| `binutils.tar.gz`, `gcc.tar.gz`, `newlib.tar.gz`, `gdb.tar.gz` | the Renesas GNURX 14.2.0.202607 sources |
| `gmp-*`, `mpfr-*`, `mpc-*`, `isl-*` | GCC's prerequisite libraries, built into the compiler |
| `SHA256SUMS` | checksums of all of the above |

The toolchain contains:

- binutils 2.44, GCC 14.2 (C and C++, with LTO) and newlib 4.4.0, configured
  with the same options as Renesas's binary (`rx-elf-gcc -v`);
- the same 104 multilibs as Renesas's binary, including RXv2, RXv3 and the
  RXv3 double-precision FPU (`-misa=v3 -mdfpu -m64bit-doubles`), in little- and
  big-endian (`-mbig-endian-data`) variants;
- newlib-nano (`--specs=nano.specs`), the simulator specs (`--specs=sim.specs`
  or `-msim`) and the RX simulator `rx-elf-run`;
- the Renesas fork of GDB 16.2 (`rx-elf-gdb`) **with Python support** and the
  TUI. The Renesas fork handles big-endian RX code in target memory and knows
  the RXv2/RXv3 registers, which upstream GDB doesn't.

The archive extracts to `gcc-14.2.0.202607-gnurx-elf/`. It was built for
`/opt/rbs/toolchain/gcc-14.2.0.202607-gnurx-elf`, but you can extract it
anywhere.

## Host requirements

Built on Debian bookworm. It needs glibc 2.35 or later (the newest symbol
version its executables use), the same as Renesas's binary. The compiler and
binutils need only the C/C++ runtime. `rx-elf-gdb` also needs these Debian
packages:

```sh
apt-get install libpython3.11 libexpat1 libgmp10 libmpfr6 libncursesw6
```

GDB uses bookworm's Python 3.11 (`/usr/bin/python3.11` and its standard
library), even in images like `python:3.9-slim-bookworm` whose default Python
is another version. Install Python packages for GDB scripts with
`python3.11 -m pip`.

## Building locally

Needs Docker and about 20 GB of free disk. Expect about 4 hours, even on a
48-core machine: most of the time goes to configuring and building newlib,
libgcc and libstdc++ once per multilib (104 times each, and libstdc++ twice,
for newlib and newlib-nano), one multilib after another. (A build without the
second libstdc++ took 3 hours on 48 cores.)

```sh
docker build -t gnurx-builder .
mkdir -p out cache
docker run --rm -e OUT_OWNER="$(id -u):$(id -g)" \
    -v "$PWD/out:/out" -v "$PWD/cache:/cache" gnurx-builder
```

- `out/` receives the toolchain tarball and `out/sources/`.
- `cache/` keeps the source downloads between runs. It's optional.
- `JOBS` (default: all CPUs) sets the parallelism: `docker run -e JOBS=8 ...`.
- `docker run ... gnurx-builder <stage> ...` runs only the named stages (see
  `ALL_STAGES` in `build.sh`, plus `package` and `run_checks`). CI uses this
  to split the build into jobs that each fit in GitHub's 6-hour job limit;
  [`scripts/ci-run.sh`](scripts/ci-run.sh) runs stages with the state kept in
  `./state`.
- To make a failed build resumable, keep the build and install directories in
  volumes: add `-v gnurx-build:/work/build -v gnurx-prefix:/opt/rbs/toolchain`.
  Each finished stage leaves a stamp, and a rerun skips the stamped stages.
  Delete the volumes (`docker volume rm gnurx-build gnurx-prefix`) to start
  from scratch.

The build runs [`scripts/check.sh`](scripts/check.sh) on the result. It checks
that the multilib list matches Renesas's (`reference/multilib.txt`), builds C
and C++ programs for several multilibs with newlib and newlib-nano, runs them
on `rx-elf-run`, and checks that GDB has Python.

`check.sh` also runs against any installed toolchain, including Renesas's own:
`scripts/check.sh /path/to/toolchain`. (Renesas's GDB fails the Python check.)

## Sources

[`sources.txt`](sources.txt) lists every download with its SHA-256. Renesas
reuses file names across releases and publishes no checksums, so the pinned
hashes are what detects a changed file. The Renesas archives have no top-level
directory.

To move to a newer Renesas release, update `sources.txt` and `VERSION` in
`build.sh`, regenerate `reference/multilib.txt` from Renesas's binary
(`rx-elf-gcc -print-multi-lib`) if the multilibs changed, and check the GCC
prerequisite versions in `gcc/contrib/download_prerequisites`.

## Licenses

GCC, binutils and GDB are under the GNU GPL; the GCC runtime libraries are
under the GCC Runtime Library Exception; newlib and libgloss are under the
licenses in their `COPYING.NEWLIB` and `COPYING.LIBGLOSS`. The toolchain
includes these in `share/doc/gnurx/`. Each release attaches the complete
sources it was built from.
