"""把仿真、计划、导入、分析串起来的高层流程，命令行与自检共用。"""
from __future__ import annotations

import os

from . import model as M
from . import synthetic as S
from .bundle import (default_devices, export_sim, import_device, import_prober, new_plan, params_block, write_manifest,
                     write_plan)

# 合成样本用的统一构建标识：六台都必须与它一致，混入别的版本或运行编号会在导入时被拒
SYNTHETIC_APP = {"version": "0.0.0-synthetic", "commitSHA": "a1b2c3d4" * 5}


def synthetic_devices():
    devices = default_devices("A")
    for dev, (family, version) in zip(devices, S.PLATFORMS):
        dev["platform"] = {"family": family, "version": version, "distribution": None}
    return devices


def planned_entries(scenario_ids, repeats=1, seed=1, conditions=None):
    """还没执行的计划条目：场景编号、重复次数、测试种子与现场条件。"""
    return [{"id": scenario_id, "instance": 1, "repeats": repeats, "seed": seed, "conditions": dict(conditions or {})}
            for scenario_id in scenario_ids]


def build_bundle(bundle_dir, plan, export_dirs, prober_dir=None):
    """写计划、逐台导入导出目录、生成清单。返回被拒绝的设备及其原因（空列表 = 全部导入成功）。"""
    os.makedirs(bundle_dir, exist_ok=True)
    write_plan(bundle_dir, plan)
    rejected = []
    for label, export_dir in export_dirs.items():
        ok, problems = import_device(bundle_dir, plan, export_dir, label)
        if not ok:
            rejected.append({"device": label, "problems": problems})
    if prober_dir:
        ok, problems = import_prober(bundle_dir, plan, prober_dir)
        if not ok:
            rejected.append({"device": M.PROBER_LABEL, "problems": problems})
    write_manifest(bundle_dir, plan["testRunID"])
    return rejected


def synthesize(work_dir, run_id, scenario_ids, seed=1, overrides=None, behavior=None, options=None, not_run=(),
               a05_matches=20, app=SYNTHETIC_APP, devices=None, repeats=None):
    """跑一遍合成套件并建好证据目录。返回 (证据目录, 执行记录, 被拒绝的导入)。
    scenario_ids 会被执行；not_run 只登记不执行。overrides 是显式覆盖的实验参数（只改 value，来源照写）。
    repeats 是 {场景编号: 次数}：同一场景按实例号 1..n 连续执行多次，用来做「合法重复执行」的正例对照。"""
    from .catalog import DEFAULT_PARAMS
    overrides = dict(overrides or {})
    flat = {name: entry["value"] for name, entry in DEFAULT_PARAMS.items()}
    flat.update(overrides)
    sim, executed = S.run_suite(seed, list(scenario_ids) + [s for s in not_run], flat, matches_for_a05=a05_matches,
                                behavior=behavior, options=options, not_run=not_run, repeats=repeats)
    plan = new_plan(run_id, executed, devices or synthetic_devices(), params_block(overrides), synthetic=True, seed=seed, app=app)
    export_dir = os.path.join(work_dir, "exports")
    export_sim(sim, export_dir, run_id, app, synthetic=True)
    bundle_dir = os.path.join(work_dir, "bundle")
    rejected = build_bundle(bundle_dir, plan, {d["label"]: os.path.join(export_dir, d["label"]) for d in plan["devices"]},
                            prober_dir=os.path.join(export_dir, M.PROBER_LABEL) if sim.prober is not None else None)
    return bundle_dir, executed, rejected
