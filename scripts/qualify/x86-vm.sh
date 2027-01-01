#!/bin/sh
# x86-vm.sh OUTDIR [REGEX] -- the sandbox suites on a real x86-64 Linux kernel, from a machine that has none
#
# An x86-64 container on an ARM machine runs translated programs on an ARM
# kernel, and the translator offers no Landlock: every jail suite skips there,
# and the x86-64 half of src/ljail.c never runs. This builds HEAD in such a
# container, puts the result on a disk image and boots Debian's x86-64 kernel
# with it under QEMU. Everything is emulated, so it is slow (about five times
# slower than the container), and the suites get twelve times their time limit.
#
# OUTDIR gets console.log, junit.xml and the two archives the disk is made of
# (about 2 GB). REGEX picks the suites (ctest -R). Needs Docker and git.
# Exit: ctest's own status, or 1 when the machine did not get that far.
set -eu

SUITES='^(leftovers.*|jail_linux|exec_jail|exec_jail_cwd|verify_sandbox|testrun_confine|testrun_floor|coordinator_sandbox|serve_sandbox_owner|serve_testrun_sandbox|goal_sandbox|bmux_fleet_sandbox|gitplant|worktree_race|headless|native_extensions)$'

# ---- on the host -----------------------------------------------------------------
host() {
  [ $# -ge 1 ] || { echo "usage: $0 OUTDIR [REGEX]" >&2; exit 2; }
  here=$(cd "$(dirname "$0")" && pwd)
  mkdir -p "$1"; out=$(cd "$1" && pwd); chmod 777 "$out"
  printf '%s' "${2:-$SUITES}" > "$out/select"
  docker build -q --platform linux/amd64 -t boggart-qualify-amd64 - < "$here/linux.Dockerfile"
  docker build -q -t boggart-qualify-x86-vm - < "$here/x86-vm.Dockerfile"
  git -C "$here" bundle create -q "$out/boggart.bundle" HEAD
  docker run --rm --init --platform linux/amd64 --cpus "${CPUS:-6}" -e CMAKE_BUILD_PARALLEL_LEVEL="${CPUS:-6}" \
    --tmpfs /home/q:exec,uid=1001,gid=1001,size=7g -v "$out:/out" boggart-qualify-amd64 sh -euc '
      git clone -q /out/boggart.bundle src; cd src; git log -1 --format="commit %H"
      cmake -B build -G Ninja > /out/build.log 2>&1; cmake --build build >> /out/build.log 2>&1
      cd ..; tar --exclude="*.o" --exclude="*.a" -cf /out/src.tar src'
  docker run --rm --platform linux/amd64 -u root -v "$out:/out" boggart-qualify-amd64 \
    tar --one-file-system -C / -cf /out/userland.tar .
  docker run --rm --init --cpus "${CPUS:-6}" -v "$out:/out" -v "$here/x86-vm.sh:/x86-vm.sh:ro" \
    boggart-qualify-x86-vm sh /x86-vm.sh boot
}

# ---- in the QEMU container: make the disk, boot it, read the results off it ----------
boot() {
  [ -d /k/lib/modules ] || ln -s usr/lib /k/lib
  v=$(ls /k/lib/modules); depmod -b /k "$v"
  # the first file system: a shell, and the modules Debian's kernel needs to see the disk
  mkdir -p /i/bin /i/m /i/proc /i/dev /i/new /img /r
  cp /bb/usr/bin/busybox /i/bin/busybox
  n=10
  for f in $(for m in virtio_pci virtio_blk ext4; do modprobe -d /k -S "$v" --show-depends $m; done \
             | awk '$1 == "insmod" && !seen[$2]++ { print $2 }'); do
    n=$((n + 1)); b=$(basename "$f")
    case $f in *.xz) xz -dc "$f" > "/i/m/$n-${b%.xz}" ;; *) cp "$f" "/i/m/$n-$b" ;; esac
  done
  cat > /i/init <<'E'
#!/bin/busybox sh
/bin/busybox mount -t proc proc /proc; /bin/busybox mount -t devtmpfs dev /dev
for m in /m/*; do /bin/busybox insmod $m; done
i=0; while [ ! -b /dev/vda ] && [ $i -lt 100 ]; do /bin/busybox sleep 0.2; i=$((i + 1)); done
/bin/busybox mount -t ext4 /dev/vda /new && exec /bin/busybox switch_root /new /bin/sh /x86-vm.sh init
echo "no disk"; /bin/busybox poweroff -f
E
  chmod 755 /i/init
  (cd /i && find . | cpio -o -H newc 2>/dev/null | gzip -1) > /img/initrd
  tar -xf /out/userland.tar -C /r; tar -xf /out/src.tar -C /r/home/q --same-owner
  cp /out/select /r/select; cp /x86-vm.sh /r/x86-vm.sh
  truncate -s 8G /img/disk; mke2fs -q -F -t ext4 -d /r /img/disk
  timeout "${VM_LIMIT:-7200}" qemu-system-x86_64 -machine q35 -accel tcg,thread=multi -cpu max -smp 6 -m 8G \
    -nographic -no-reboot -nic none -kernel /k/boot/vmlinuz-* -initrd /img/initrd \
    -append "console=ttyS0 quiet panic=-1" -drive file=/img/disk,if=virtio,format=raw,cache=unsafe 2>&1 \
    | tee /out/console.log
  e2fsck -fy /img/disk > /dev/null 2>&1 || true
  debugfs -R "dump /home/q/junit.xml /out/junit.xml" /img/disk 2>/dev/null
  rc=$(sed -n 's/^suites exit \([0-9]*\).*/\1/p' /out/console.log | tail -1)
  exit "${rc:-1}"
}

# ---- in the machine, as process 1 ---------------------------------------------------
init() {
  set +eu
  export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
  mount -t proc proc /proc; mount -t sysfs sys /sys; mount -t devtmpfs dev /dev 2>/dev/null
  mount -t securityfs security /sys/kernel/security; mount -t cgroup2 cgroup /sys/fs/cgroup
  mkdir -p /dev/pts /dev/shm
  mount -t devpts -o gid=5,mode=620,ptmxmode=666 devpts /dev/pts
  mount -t tmpfs -o mode=1777 shm /dev/shm; mount -t tmpfs -o mode=755 run /run
  mount -t tmpfs -o mode=1777,size=3g tmp /tmp
  ln -sf /proc/self/fd /dev/fd; ln -sf fd/0 /dev/stdin; ln -sf fd/1 /dev/stdout; ln -sf fd/2 /dev/stderr
  # the loopback device, up (the image has no ip)
  python3 -c 'import fcntl,socket,struct; fcntl.ioctl(socket.socket(), 0x8914, struct.pack("16sh", b"lo", 0x49))'
  hostname x86vm; echo "127.0.0.1 localhost x86vm" > /etc/hosts
  uname -srvm; echo "security modules: $(cat /sys/kernel/security/lsm)"
  setpriv --reuid 1001 --regid 1001 --init-groups \
    env -i HOME=/home/q USER=q LANG=C.UTF-8 PATH="$PATH" sh /x86-vm.sh suites
  echo "suites exit $?"
  sync; mount -o remount,ro /; echo o > /proc/sysrq-trigger; sleep 60
}

suites() {
  set +e
  cd /home/q/src || exit 1
  mkdir -p /tmp/doctor; env HOME=/tmp/doctor BOGGART_HOME=/tmp/doctor/.boggart ./boggart doctor 2>&1 | grep -i "jail"
  # more time for everything: nothing here is as fast as what the limits were set for
  find build -name CTestTestfile.cmake -exec perl -pi -e 's/TIMEOUT "(\d+)"/"TIMEOUT \"" . $1 * 12 . "\""/ge' {} +
  cd build && xvfb-run -a -s "-screen 0 1920x1200x24" \
    ctest -j 2 --output-on-failure --output-junit /home/q/junit.xml -R "$(cat /select)"
}

case ${1:-} in
  boot|init|suites) "$1" ;;
  *) host "$@" ;;
esac
