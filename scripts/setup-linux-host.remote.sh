#!/bin/bash
# 实体 Linux 主机的 Tauri 构建工具链初始化（用户级，不需要 sudo；幂等，可重复执行）。
# 用法（本机）：ssh <host> bash -s < scripts/setup-linux-host.remote.sh
# 安装内容：rustup + stable（经 rsproxy 镜像）、cargo 镜像配置、Node LTS 22（官方 tarball → ~/.local/node）、
# npm 镜像、libudev 用户级 shim（系统缺 libudev-dev；Rust udev crate 自带 FFI，只需可链接的 .so 与 .pc）。
set -euo pipefail
PREFIX="$HOME/.local"
mkdir -p "$PREFIX/bin" "$PREFIX/lib/pkgconfig" "$PREFIX/share"
# 非交互 SSH 的 PATH 很干净：先把用户级工具链放进 PATH（npm 的 shebang 走 env node）
export PATH="$PREFIX/bin:$PREFIX/node/bin:$HOME/.cargo/bin:$PATH"
export PKG_CONFIG_PATH="$PREFIX/lib/pkgconfig:${PKG_CONFIG_PATH:-}"

echo "== 1. rustup (rsproxy) =="
if ! command -v "$HOME/.cargo/bin/cargo" >/dev/null 2>&1; then
  export RUSTUP_DIST_SERVER=https://rsproxy.cn RUSTUP_UPDATE_ROOT=https://rsproxy.cn/rustup
  curl -sSf https://rsproxy.cn/rustup-init.sh | sh -s -- -y --profile minimal --default-toolchain stable --no-modify-path
else
  echo "cargo already present: $("$HOME/.cargo/bin/cargo" --version)"
fi
cat > "$HOME/.cargo/config.toml" <<'EOF'
# crates.io 镜像（与本机一致：crates 走 rsproxy.cn）
[source.crates-io]
replace-with = 'rsproxy-sparse'
[source.rsproxy-sparse]
registry = "sparse+https://rsproxy.cn/index/"
[net]
git-fetch-with-cli = true
EOF
for b in cargo rustc rustup; do ln -sf "$HOME/.cargo/bin/$b" "$PREFIX/bin/$b"; done
grep -q 'PREFIX/bin' "$HOME/.bashrc" 2>/dev/null || printf '\nexport PATH="$HOME/.local/bin:$HOME/.local/node/bin:$PATH"\nexport PKG_CONFIG_PATH="$HOME/.local/lib/pkgconfig:${PKG_CONFIG_PATH:-}"\n' >> "$HOME/.bashrc"

echo "== 2. Node LTS 22 (official tarball) =="
NODE_DIR="$PREFIX/node"
if [ ! -x "$NODE_DIR/bin/node" ]; then
  SUMS="$(curl -sSf --max-time 60 https://nodejs.org/dist/latest-v22.x/SHASUMS256.txt)"
  TARBALL="$(echo "$SUMS" | grep -oE 'node-v22[0-9.]+-linux-x64.tar.xz' | head -1)"
  [ -n "$TARBALL" ] || { echo "cannot determine Node LTS tarball" >&2; exit 1; }
  EXPECTED="$(echo "$SUMS" | grep " $TARBALL\$" | awk '{print $1}')"
  TMP="$(mktemp -d)"
  curl -sSfL --max-time 600 -o "$TMP/$TARBALL" "https://nodejs.org/dist/latest-v22.x/$TARBALL"
  echo "$EXPECTED  $TMP/$TARBALL" | sha256sum -c - >/dev/null
  rm -rf "$NODE_DIR" && mkdir -p "$NODE_DIR" && tar -xJf "$TMP/$TARBALL" -C "$NODE_DIR" --strip-components=1
  rm -rf "$TMP"
fi
for b in node npm npx; do ln -sf "$NODE_DIR/bin/$b" "$PREFIX/bin/$b"; done
"$NODE_DIR/bin/npm" config set registry https://registry.npmmirror.com >/dev/null
echo "node: $("$NODE_DIR/bin/node" --version), npm: $("$NODE_DIR/bin/npm" --version)"

echo "== 3. libudev 用户级 shim（系统只有 libudev.so.1）=="
if ! pkg-config --exists libudev 2>/dev/null && ! PKG_CONFIG_PATH="$PREFIX/lib/pkgconfig" pkg-config --exists libudev 2>/dev/null; then
  SONAME="$(ls /usr/lib/x86_64-linux-gnu/libudev.so.1 /lib/x86_64-linux-gnu/libudev.so.1 2>/dev/null | head -1)"
  [ -n "$SONAME" ] || { echo "libudev.so.1 not found" >&2; exit 1; }
  ln -sf "$SONAME" "$PREFIX/lib/libudev.so"
  cat > "$PREFIX/lib/pkgconfig/libudev.pc" <<EOF
prefix=$PREFIX
Name: libudev
Description: user-level shim over the system libudev.so.1 (no libudev-dev installed)
Version: 1.7.12
Libs: -L${prefix}/lib -ludev
EOF
fi
PKG_CONFIG_PATH="$PREFIX/lib/pkgconfig" pkg-config --modversion libudev

echo "== done =="
echo "PATH for builds: $HOME/.local/bin:$NODE_DIR/bin:\$PATH  PKG_CONFIG_PATH=$PREFIX/lib/pkgconfig"
