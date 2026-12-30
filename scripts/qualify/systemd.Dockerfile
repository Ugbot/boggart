# The Linux qualification image with systemd as its first process, for
# scripts/qualify/service.sh; see docs/research/qualification/README.md.
FROM boggart-qualify
USER root
RUN apt-get update && apt-get install -y --no-install-recommends \
  systemd systemd-sysv dbus dbus-user-session libpam-systemd
CMD ["/sbin/init"]
