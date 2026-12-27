#!/bin/bash
# scripts/test-mds-ble-build.sh — 蓝牙 Stage P1 Rust 原型离线回归入口（由 validate-all.sh 自动发现）
# 覆盖默认/无默认特性的 check 与 test、方向 A/B 内存 self-test、CoreBluetooth/零 GPL 动态链接，
# 以及 #533 HOST 与 TARGET 跨目标构建脚本回归。全程静音、纯内存自测、不占用蓝牙硬件。
set -euo pipefail
cd "$(dirname "$0")/.."
export MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1
export MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN=builtin
exec bash crates/mds-ble/scripts/test-mds-ble.sh
