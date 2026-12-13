"""Turns gitleaks' config/gitleaks.toml into the JSON Joseph.Secrets reads.

    python3 -I dev/secrets/convert.py path/to/gitleaks.toml TAG > gitleaks.json

The rules are copied as they are, in their order, with the global allowlist,
under "source": the tag and the SHA-256 of the TOML file.
"""

import hashlib
import json
import sys
import tomllib


def main():
    path, tag = sys.argv[1], sys.argv[2]

    with open(path, "rb") as f:
        raw = f.read()

    config = tomllib.loads(raw.decode("utf-8"))

    out = {
        "source": {
            "project": "https://github.com/gitleaks/gitleaks",
            "file": "config/gitleaks.toml",
            "tag": tag,
            "sha256": hashlib.sha256(raw).hexdigest(),
            "licence": "MIT, see LICENSE.gitleaks",
        },
        "allowlist": config.get("allowlist", {}),
        "rules": config["rules"],
    }

    json.dump(out, sys.stdout, indent=1, sort_keys=False, ensure_ascii=False)
    sys.stdout.write("\n")


if __name__ == "__main__":
    main()
