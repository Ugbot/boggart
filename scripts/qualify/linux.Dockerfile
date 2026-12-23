# What scripts/qualify.sh needs on Linux; see docs/research/qualification/README.md.
FROM ubuntu:24.04
# The build's packages are the ones .github/workflows/ci.yml installs. The rest
# are for the suites: a virtual display and software GL, fonts for the glyph
# suites, and the tools some suites drive for real and skip without.
RUN apt-get update && apt-get install -y --no-install-recommends \
  cmake ninja-build gcc g++ make pkg-config git ca-certificates curl \
  libx11-dev libxext-dev libxrandr-dev libxcursor-dev libxi-dev libxfixes-dev \
  libxss-dev libxtst-dev libxkbcommon-dev libwayland-dev wayland-protocols \
  libdecor-0-dev libgl-dev libegl-dev \
  xvfb xauth libgl1-mesa-dri libglx-mesa0 libegl-mesa0 \
  fonts-dejavu-core fonts-noto-color-emoji fonts-noto-cjk \
  python3 python3-pytest nodejs tmux less procps \
  && useradd -m -s /bin/bash q
# Not root: permission checks and the jail behave differently for root.
USER q
WORKDIR /home/q
