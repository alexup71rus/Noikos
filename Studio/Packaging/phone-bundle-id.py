import os
from pathlib import Path
import re
import sys


legacy_key = "SUPERGEM_BUNDLE_ID"
current_key = "NOIKOS_BUNDLE_ID"
settings = {}
for config in [Path(sys.argv[1]), Path(sys.argv[2])]:
    if not config.is_file():
        continue
    for line in config.read_text(encoding="utf-8").splitlines():
        key, separator, value = line.partition("=")
        if separator and key.strip() in (legacy_key, current_key):
            settings[key.strip()] = value.partition("//")[0].strip()

legacy = settings.get(legacy_key, "")
current = settings.get(current_key, "")
if current in (f"$({legacy_key})", "${" + legacy_key + "}"):
    current = legacy

bundle_id = os.environ.get(current_key) or os.environ.get(legacy_key) or current or legacy
if not re.fullmatch(r"[A-Za-z0-9.-]+", bundle_id):
    sys.exit("Проверьте NOIKOS_BUNDLE_ID в настройках подписи.")
print(bundle_id)
