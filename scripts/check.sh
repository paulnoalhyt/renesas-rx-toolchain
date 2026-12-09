#!/usr/bin/env bash
# Check an installed GNURX toolchain. Needs only bash and the toolchain, so it
# can run both in the build container and in a clean runtime image.
#
# usage: check.sh <toolchain prefix>
set -euo pipefail

PREFIX=${1:?usage: check.sh <toolchain prefix>}
HERE=$(cd "$(dirname "$0")" && pwd)
REFERENCE=$HERE/../reference/multilib.txt
T=$PREFIX/bin/rx-elf
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
cd "$TMP"
failures=0

pass() { printf 'ok    %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*"; failures=$((failures + 1)); }

"$T-gcc" --version | head -1
"$T-ld" --version | head -1
"$T-gdb" --version | head -1

# 1. Same multilibs as the Renesas binary (104 entries, including the
#    big-endian RXv3 double-precision FPU ones).
if diff -u "$REFERENCE" <("$T-gcc" -print-multi-lib) > "$TMP/multilib.diff"; then
    pass "multilib list matches the Renesas toolchain ($(wc -l < "$REFERENCE") entries)"
else
    fail "multilib list differs from the Renesas toolchain:"
    cat "$TMP/multilib.diff"
fi

for e in little big; do
    d=$("$T-gcc" -misa=v3 -mdfpu -m64bit-doubles -m$e-endian-data -print-multi-directory)
    if [[ "$d" == *rxv3* ]]; then
        pass "RXv3 DFPU $e-endian multilib: $d"
    else
        fail "RXv3 DFPU $e-endian selects multilib '$d'"
    fi
done

# 2. Compile, link and run programs on the simulator, for several multilibs,
#    with the full newlib and with newlib-nano.
cat > "$TMP/hello.c" <<'EOF'
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
int main(void) {
    volatile double a = 1.5, b = 2.25;
    char *p = malloc(32);
    snprintf(p, 32, "%d %ld", (int)(a * b * 100), 123456789L);
    printf("hello %s\n", p);
    int empty = strcmp(p, "") == 0;
    free(p);
    return empty;
}
EOF
cat > "$TMP/hello.cpp" <<'EOF'
#include <cstdio>
#include <stdexcept>
#include <string>
#include <vector>
int main() {
    std::vector<std::string> v{"hello", "c++"};
    try {
        throw std::runtime_error(v[0] + " " + v[1]);
    } catch (const std::exception &e) {
        std::printf("%s\n", e.what());
    }
    return 0;
}
EOF

MULTILIBS=(
    ""
    "-mbig-endian-data"
    "-mcpu=rx64m"
    "-misa=v3"
    "-misa=v3 -mdfpu -m64bit-doubles"
    "-misa=v3 -mdfpu -m64bit-doubles -mbig-endian-data"
    "-nofpu -mjsr -mno-allow-string-insns"
)

run_sim() {  # $1: description, $2: elf, $3: expected output
    local out
    if out=$(timeout 60 "$T-run" "$2" 2>&1) && [[ "$out" == "$3" ]]; then
        pass "$1: runs on rx-elf-run"
    else
        fail "$1: rx-elf-run output '$out', expected '$3'"
    fi
}

for flags in "${MULTILIBS[@]}"; do
    for specs in "" "--specs=nano.specs --specs=sim.specs"; do
        desc="C   [${flags:-default}${specs:+ $specs}]"
        # shellcheck disable=SC2086
        if "$T-gcc" $flags $specs -msim -O2 "$TMP/hello.c" -o "$TMP/hello.elf" 2> "$TMP/err"; then
            pass "$desc: compiles and links"
        else
            fail "$desc: build failed"; head -5 "$TMP/err"; continue
        fi
        run_sim "$desc" "$TMP/hello.elf" "hello 337 123456789"
    done
    desc="C++ [${flags:-default}]"
    # shellcheck disable=SC2086
    if "$T-g++" $flags -msim -O2 "$TMP/hello.cpp" -o "$TMP/hello-cpp.elf" 2> "$TMP/err"; then
        pass "$desc: compiles and links"
        run_sim "$desc" "$TMP/hello-cpp.elf" "hello c++"
    else
        fail "$desc: build failed"; head -5 "$TMP/err"
    fi
done

# Big-endian output must be an elf32-rx-be object.
"$T-gcc" -misa=v3 -mdfpu -m64bit-doubles -mbig-endian-data -O2 -g "$TMP/hello.c" \
    -o "$TMP/be.elf"
if grep -q 'elf32-rx-be' <<< "$("$T-objdump" -f "$TMP/be.elf")"; then
    pass "big-endian link produces elf32-rx-be"
else
    fail "big-endian link format: $("$T-objdump" -f "$TMP/be.elf" | grep format)"
fi

# LTO goes through the linker plugin.
if "$T-gcc" -flto -O2 -msim "$TMP/hello.c" -o "$TMP/lto.elf" 2> "$TMP/err"; then
    pass "LTO build links"
else
    fail "LTO build failed"; cat "$TMP/err"
fi

# 3. GDB has Python and knows the RX architectures.
if out=$("$T-gdb" -nx -batch \
        -ex 'python import sys; print("python", sys.version.split()[0])' \
        -ex 'set architecture rx:v3' -ex 'show architecture' 2>&1) \
   && grep -q '^python 3' <<< "$out" && grep -q 'rx:v3' <<< "$out"; then
    pass "gdb: $(grep '^python' <<< "$out"), architecture rx:v3"
else
    fail "gdb python/architecture check:"; echo "$out"
fi

if out=$("$T-gdb" -nx -batch -ex 'file '"$TMP/be.elf" -ex 'info line main' 2>&1) \
   && grep -q 'hello.c' <<< "$out"; then
    pass "gdb reads RX ELF files"
else
    fail "gdb could not read an RX ELF:"; echo "$out"
fi

echo
if (( failures )); then
    echo "$failures check(s) failed"
    exit 1
fi
echo "all checks passed"
