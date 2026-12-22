"""Exercise every Zig fuzz target with an independent search budget."""
import argparse
from pathlib import Path
import re
import subprocess
import sys


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("iterations", type=int)
    args = parser.parse_args()
    if args.iterations < 1:
        parser.error("iterations must be positive")
    root = Path(__file__).resolve().parents[1]
    names = re.findall(r'^test "(fuzz: [^"]+)"', (root / "src/fuzz.zig").read_text(), re.M)
    if not names:
        parser.error("no fuzz tests in src/fuzz.zig")
    failed = []
    for name in names:
        print(f"Running {name}", flush=True)
        # A combined run can spend the entire global budget on the first test.
        run = subprocess.run(
            ["zig", "build", "fuzz", "-Doptimize=ReleaseSafe", f"-Dfuzz-target={name}",
             f"--fuzz={args.iterations}", "--summary", "all"],
            cwd=root, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
        )
        print(run.stdout, flush=True)
        if run.returncode or name not in run.stdout or "Runs:" not in run.stdout:
            failed.append(name)
    if failed:
        sys.exit("Missing or failed fuzz runs: " + ", ".join(failed))


if __name__ == "__main__":
    main()
