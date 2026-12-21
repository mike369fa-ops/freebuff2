#!/bin/sh
# verify.sh — sanity checks for the clean bootstrap chroot.
set -eu

. /bootstrap/env.sh

fail=0
ok() { printf '[verify] OK   %s\n' "$*"; }
bad() { printf '[verify] FAIL %s\n' "$*" >&2; fail=1; }

if /bin/busybox sh -c 'test 1 -eq 1'; then
  ok "static busybox: $(/bin/busybox | head -1)"
else
  bad "static busybox"
fi

if [ -x /bin/bash ] && /bin/bash -c 'exit 0'; then
  ok "static bash: $(/bin/bash --version | head -1)"
else
  bad "static bash"
fi

if [ -x /bootstrap/bin/tcc ] && /bootstrap/bin/tcc -v >/dev/null 2>&1; then
  ok "seed tcc: $(/bootstrap/bin/tcc -v 2>&1 | head -1)"
else
  bad "seed tcc"
fi

if [ -x /bootstrap/bin/make ] && /bootstrap/bin/make --version >/dev/null 2>&1; then
  ok "seed make: $(/bootstrap/bin/make --version | head -1)"
else
  bad "seed make"
fi

if (cd /src && sha256sum -c SHA256SUMS >/dev/null 2>&1); then
  ok "sources: $(ls /src/*.tar.* | wc -l) archives verified"
else
  bad "source checksums"
fi

cat > /tmp/verify-hello.c <<'EOF'
#include <stdio.h>
int main(void) {
    puts("verify hello");
    return 0;
}
EOF

if tcc -o /tmp/verify-hello /tmp/verify-hello.c \
   && /tmp/verify-hello | grep -q "verify hello"; then
  ok "seed tcc compile + run"
else
  bad "seed tcc compile + run"
fi

if [ -x /bootstrap/out/tcc/bin/tcc ]; then
  if /bootstrap/out/tcc/bin/tcc -o /tmp/verify-hello2 /tmp/verify-hello.c \
     && /tmp/verify-hello2 | grep -q "verify hello"; then
    ok "rebuilt tcc compile + run"
  else
    bad "rebuilt tcc compile + run"
  fi
fi

exit "$fail"
