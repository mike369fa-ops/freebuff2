#!/bin/sh
# boot-init.sh — PID 1 inside the freebuff2 distribution initramfs.
# The initramfs root IS the bootstrap rootfs (static busybox/bash, TinyCC seed,
# GNU make, /src sources, /develop tooling), so this script only brings up
# pseudo-filesystems and spawns interactive shells on VGA and serial consoles.
export PATH=/bootstrap/bin:/bin
export HOME=/root
export TERM=linux
umask 022

mount -t devtmpfs devtmpfs /dev 2>/dev/null || true
mount -t proc proc /proc 2>/dev/null || true
mount -t sysfs sysfs /sys 2>/dev/null || true
mount -t devpts devpts /dev/pts 2>/dev/null || true
mount -t tmpfs tmpfs /tmp 2>/dev/null || true
chmod 1777 /tmp 2>/dev/null || true
mkdir -p /dev/pts /dev/shm /run /root /build /bootstrap/out 2>/dev/null || true

[ -e /dev/null ] || mknod /dev/null c 1 3 2>/dev/null || true
[ -e /dev/console ] || mknod /dev/console c 5 1 2>/dev/null || true
[ -e /dev/tty ] || mknod /dev/tty c 5 0 2>/dev/null || true
[ -e /dev/tty1 ] || mknod /dev/tty1 c 4 1 2>/dev/null || true
[ -e /dev/ttyS0 ] || mknod /dev/ttyS0 c 4 64 2>/dev/null || true

banner='freebuff2 bootstrap distribution disk ready.
Run: /bootstrap/verify.sh    or    /bootstrap/bootstrap.sh all
Sources: /src    Development tree: /develop'
printf '%s\n' "$banner" > /dev/console 2>/dev/null || true
for tty in /dev/tty1 /dev/ttyS0; do
  [ -c "$tty" ] && printf '\n%s\n' "$banner" > "$tty" 2>/dev/null || true
done

while true; do
  pids=""
  for tty in /dev/tty1 /dev/ttyS0; do
    if [ -c "$tty" ]; then
      (
        exec <"$tty" >"$tty" 2>&1
        exec /bin/sh -i
      ) &
      pids="$pids $!"
    fi
  done
  [ -n "$pids" ] && wait
  sleep 1
done
