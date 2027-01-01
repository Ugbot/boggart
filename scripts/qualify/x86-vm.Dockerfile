# QEMU and Debian's x86-64 kernel, for scripts/qualify/x86-vm.sh.
FROM debian:trixie-slim
RUN apt-get update && apt-get install -y --no-install-recommends \
  qemu-system-x86 e2fsprogs ca-certificates kmod cpio xz-utils
# The kernel and a static shell for its first file system, unpacked, not installed.
RUN dpkg --add-architecture amd64 && apt-get update && mkdir /k /bb \
  && p=$(apt-cache depends linux-image-amd64:amd64 | awk '/Depends: linux-image-[0-9]/{print $2; exit}') \
  && cd /k && apt-get download "$p" && dpkg-deb -x linux-image-*.deb /k \
  && cd /bb && apt-get download busybox-static:amd64 && dpkg-deb -x busybox-static*.deb /bb
