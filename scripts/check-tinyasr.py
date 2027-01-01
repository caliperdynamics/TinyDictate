"""Compare reviewed upstream revisions without downloading weights or modifying a checkout."""
import json
from pathlib import Path
import subprocess
import sys

HERE = Path(__file__).resolve().parent
ENGINE = "https://github.com/dkaraush/tinyasr"
MODELS = "https://huggingface.co/api/models/TelegramMessenger/TinyASR?blobs=true"


def differences(head, files):
    expected = json.loads((HERE / "tinyasr-models.json").read_text())
    expected["tinyasr main"] = (HERE / "tinyasr.rev").read_text().strip()
    current = dict(files, **{"tinyasr main": head})
    return [f"{name}: {old} -> {current.get(name, 'missing')}"
            for name, old in expected.items() if current.get(name) != old]


def main():
    try:
        head = subprocess.check_output(
            ["git", "ls-remote", "--exit-code", ENGINE, "refs/heads/main"],
            text=True, timeout=45).split()[0]
        data = json.loads(subprocess.check_output(
            ["curl", "-fsSL", "--max-time", "45", "--retry", "2", MODELS]))
        # A Git LFS pointer changes when the underlying model changes.
        files = {item["rfilename"]: item["blobId"] for item in data["siblings"]}
        changes = differences(head, files)
    except (OSError, subprocess.SubprocessError, KeyError, ValueError, IndexError, TypeError) as error:
        print(f"Could not check TinyASR: {error}", file=sys.stderr)
        return 2
    if changes:
        print("TinyASR changes need review before updating the pins:", *changes, sep="\\n")
        return 1
    print("TinyASR main, model manifest and default model files match the reviewed revisions.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
