"""Check DeepSeek's fixed alias and memory profile. test_lifecycle exercises
the variable launch port from controller submission through the worker's exec.
"""
import pathlib
import re

root = pathlib.Path(__file__).resolve().parent.parent
runsh = (root / "scripts/deepseek/run.sh").read_text(encoding="utf-8")

alias = re.search(r"--alias (\S+)", runsh)
assert alias and alias.group(1) == "DeepSeek-V4-Flash", "deepseek alias drift"

# The compact memory estimate applies only to this fixed server profile.
for flag, value in [("--ctx-size", "4096"), ("--parallel", "1"), ("--batch-size", "512"), ("--ubatch-size", "128")]:
    assert re.findall(rf"{flag} (\d+)\b", runsh) == [value], f"DeepSeek memory profile drift: {flag}"

print("deepseek launch contract: alias and compact profile aligned")