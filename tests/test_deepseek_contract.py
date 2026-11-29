"""Contract test: the DeepSeek launch configuration is duplicated across
scripts/models.sh (registration/ports) and scripts/deepseek/run.sh (launcher).
Both must agree on the port and the llama.cpp alias; if the launch contract
drifts, a registered model would bind a different port than the app expects.
"""
import pathlib
import re

root = pathlib.Path(__file__).resolve().parent.parent
shell = (root / "scripts/models.sh").read_text(encoding="utf-8")
runsh = (root / "scripts/deepseek/run.sh").read_text(encoding="utf-8")

# The registered deepseek port in models.sh (its case line) must equal the
# launcher's --port; the launcher's --alias must stay DeepSeek-V4-Flash.
port_match = re.search(r"deepseek\)[^\n]*port=(\d+)", shell)
assert port_match, "deepseek port line missing from models.sh"
port = port_match.group(1)

run_port = re.search(r"--port (\d+)", runsh)
assert run_port, "deepseek launcher --port missing"
assert run_port.group(1) == port, f"deepseek port drift: models.sh={port} run.sh={run_port.group(1)}"

alias = re.search(r"--alias (\S+)", runsh)
assert alias and alias.group(1) == "DeepSeek-V4-Flash", "deepseek alias drift"

# The endpoint mapping in models.sh must report the same port.
endpoint = re.search(r'"\$\{prefix\}deepseek-flash"\) echo (\d+);;', shell)
assert endpoint and endpoint.group(1) == port, "deepseek endpoint mapping drift"

# The compact memory estimate applies only to this fixed server profile.
for flag, value in [("--ctx-size", "4096"), ("--parallel", "1"), ("--batch-size", "512"), ("--ubatch-size", "128")]:
    assert re.findall(rf"{flag} (\d+)\b", runsh) == [value], f"DeepSeek memory profile drift: {flag}"

print("deepseek launch contract: port + alias + endpoint + compact profile aligned")