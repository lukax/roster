"""Contract test: the model display-name/alias derivation is a cross-language
contract with two implementations (Swift main.swift LocalModel.library and the
shell alias derivation in scripts/models.sh). The rule is pinned here with
fixtures, and both implementations must still carry the authoritative pattern.

Keep the fixtures mirrored with either implementation when the rule changes.
"""
import pathlib
import re

root = pathlib.Path(__file__).resolve().parent.parent

# Authoritative rule (Swift, main.swift): from a weights file name drop the
# .gguf extension, shard numbering, and the trailing quantization tag.
SHARD = re.compile(r"-[0-9]+-of-[0-9]+$")
QUANT = re.compile(r"(-UD)?-(I?Q[0-9][A-Z0-9_]*|B?F16|F32)$", re.I)


def derive(name: str) -> str:
    stem = name[:-len(".gguf")] if name.endswith(".gguf") else name
    return QUANT.sub("", SHARD.sub("", stem))


CASES = {
    "Qwen3.6-35B-A3B-UD-Q4_K_M.gguf": "Qwen3.6-35B-A3B",
    "Qwen3.8-27B-UD-Q6_K.gguf": "Qwen3.8-27B",
    "DeepSeek-V4-Flash-0731-00001-of-00003.gguf": "DeepSeek-V4-Flash-0731",
    "stories260K.gguf": "stories260K",
    "model-Q8_0.gguf": "model",
    "model-BF16.gguf": "model",
    "model-F32.gguf": "model",
    "tokenizer.json": "tokenizer.json",
}

for name, expected in CASES.items():
    got = derive(name)
    assert got == expected, f"{name}: expected {expected!r}, got {got!r}"

# Both implementations must still contain the authoritative pattern fragments.
swift = (root / "main.swift").read_text(encoding="utf-8")
shell = (root / "scripts/models.sh").read_text(encoding="utf-8")
assert "[0-9]+-of-[0-9]+" in swift, "Swift shard rule drifted"
assert "I?Q" in swift and "UD" in swift, "Swift quant rule drifted"
assert "of-[0-9]" in shell, "shell shard rule drifted"
assert "Qq][0-9]" in shell or "Q[0-9]" in shell, "shell quant rule drifted"

print("name contract: fixtures + source anchors OK")