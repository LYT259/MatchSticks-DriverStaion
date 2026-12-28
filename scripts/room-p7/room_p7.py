#!/usr/bin/env python3
"""room-p7 命令行入口：ADR-0031 P7 六机联机验证的计划、证据导入与离线分析。

用法：python3 scripts/room-p7/room_p7.py <子命令> …（子命令见 --help；手册见 docs/room-p7-field-manual.md）
只用 Python 3.9+ 标准库。退出码：0 通过，1 有失败，2 没法分析，3 判不了或有场景没执行。
"""
import os
import sys

sys.dont_write_bytecode = True  # 不在仓库里留 __pycache__
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from room_p7_lib.cli import main  # noqa: E402

if __name__ == "__main__":
    sys.exit(main())
