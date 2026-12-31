# What scripts/qualify.sh needs on Linux; see docs/research/qualification/README.md.
FROM ubuntu:24.04
# The -dev packages are what SDL3 compiles its video backends against. CMake
# fetches SDL itself, and it configures without most of them: it then builds a
# dummy video driver, and Studio starts and opens nothing.
#   libx11-dev, libxext-dev ... libxss-dev   X11 and its extensions; Xext is a hard error
#   libxtst-dev                              XTEST: SDL 3 stops the configure without it
#   libxkbcommon-dev, libwayland-dev, wayland-protocols   Wayland: all three, or it is off
#   libdecor-0-dev                           a title bar on GNOME's Wayland
#   libgl-dev, libegl-dev                    OpenGL
# The rest are for the suites: a virtual display and software GL, fonts for the
# glyph suites, and the tools some suites drive for real and skip without.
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
