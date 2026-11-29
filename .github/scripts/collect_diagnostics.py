"""Print recent simulator diagnostics and keep xcresult attachments in runner temp."""

import codecs
from itertools import islice
import os
from pathlib import Path
import subprocess
import tempfile


def show_files(directory, pattern, limit=None):
    print(f"=== {directory} ===", flush=True)
    try:
        entries = []
        for path in directory.iterdir():
            try:
                entries.append((path.stat().st_mtime_ns, path))
            except OSError as error:
                print(error)
    except OSError as error:
        print(error)
        return

    paths = [path for _, path in sorted(entries, reverse=True)]
    for path in paths[:20]:
        print(path.name)
    reports = (path for path in paths if path.match(pattern) and path.is_file())
    for path in islice(reports, 6):
        print(f"----- {path} -----")
        try:
            with path.open("rb") as handle:
                data = handle.read() if limit is None else handle.read(limit + 1)
            truncated = limit is not None and len(data) > limit
            # A byte limit may bisect the last UTF-8 character.
            text = codecs.getincrementaldecoder("utf-8")().decode(data[:limit], final=not truncated)
            if any(ord(char) < 32 and char not in "\t\r\n" for char in text):
                print("[binary file; contents omitted]")
            else:
                print(text)
                if truncated:
                    print("[preview truncated]")
        except UnicodeDecodeError:
            print("[binary file; contents omitted]")
        except OSError as error:
            print(error)


def main():
    reports = Path.home() / "Library/Logs/DiagnosticReports"
    for directory in (reports, reports / "Retired"):
        show_files(directory, "*.ips")

    bundle = Path("TestResults.xcresult")
    if not bundle.exists():
        print(f"{bundle} unavailable; attachment export skipped")
        return
    folder = Path(tempfile.mkdtemp(prefix="xcresult-", dir=os.environ["RUNNER_TEMP"])) / "attachments"
    result = subprocess.run(["xcrun", "xcresulttool", "export", "attachments", "--path", str(bundle),
                             "--output-path", str(folder)], check=False)
    if result.returncode:
        print(f"xcresulttool attachment export exited with {result.returncode}")
    show_files(folder, "*", limit=120_000)


if __name__ == "__main__":
    main()
