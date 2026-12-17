#!/usr/bin/env bash
# Immich PostgreSQL major / vchord extension compatibility guard.
#
# Immich is the only CNPG cluster with extensions, and it preloads vchord.so.
# The CNPG operand image and the vchord extension image must target the same
# PostgreSQL major: a base-image major bump with the old extension image makes
# the target postmaster fail to load vchord.so and leaves immich-database down
# (2026-12-14 PG18 -> PG19 outage, rolled back in f1812da).
#
# This guard is also the migration reminder:
#   - fail if cnpg.imageName and the vchord image disagree on the PG major;
#   - fail if custom vchord paths name a different PG major;
#   - fail if Renovate would propose a Postgres major bump for Immich.
# Migration checklist: docs/immich-postgres-upgrade.md.
set -euo pipefail
cd "$(dirname "$0")/.."

python3 - <<'PY'
import fnmatch
import json
import re
import sys
from pathlib import Path

import yaml

ERRORS = []


def fail(message):
    ERRORS.append(message)


def major_from_cnpg_image(image):
    # ghcr.io/cloudnative-pg/postgresql:18.7-system-trixie
    m = re.match(r"^ghcr\.io/cloudnative-pg/postgresql:(\d+)(?:[.\-]|$)", image)
    return m.group(1) if m else None


def major_from_vchord_image(ref):
    tag = ref.rsplit(":", 1)[-1]
    # tensorchord/vchord-scratch:pg18-v1.1.1
    m = re.search(r"(?:^|-)pg(\d+)(?:-|$)", tag)
    if m:
        return m.group(1)
    # pgsty/cnpg/vchord:1.5.0-19
    m = re.search(r"-(1[5-9]|2\d)$", tag)
    if m:
        return m.group(1)
    # grzonu/vchord-cnpg:19-1.5.0
    m = re.match(r"^(\d+)-", tag)
    if m:
        return m.group(1)
    return None


def matches_pattern(patterns, value, glob=False):
    for pattern in patterns or []:
        if not isinstance(pattern, str):
            continue
        if len(pattern) >= 2 and pattern.startswith("/") and pattern.endswith("/"):
            if re.search(pattern[1:-1], value):
                return True
        elif glob and fnmatch.fnmatchcase(value, pattern):
            return True
        elif pattern == value:
            return True
    return False


values = yaml.safe_load(Path("apps/immich/values.yaml").read_text()) or {}
cnpg = values.get("cnpg") or {}
image_name = cnpg.get("imageName") or ""
base_major = major_from_cnpg_image(image_name)
if base_major is None:
    fail(f"apps/immich/values.yaml: cannot infer Postgres major from cnpg.imageName={image_name!r}")

pg = cnpg.get("postgresql") or {}
extensions = pg.get("extensions") or []
vchord = next(
    (e for e in extensions if isinstance(e, dict) and e.get("name") == "vchord"),
    None,
)
if vchord is None:
    fail("apps/immich/values.yaml: cnpg.postgresql.extensions must declare the vchord extension")
    vchord = {}

ext_ref = ((vchord.get("image") or {}).get("reference")) or ""
ext_major = major_from_vchord_image(ext_ref)
if ext_major is None:
    fail(
        "apps/immich/values.yaml: cannot infer Postgres major from vchord image "
        f"reference {ext_ref!r}; update scripts/check-immich-pg-guard.sh for the new tag layout"
    )
if base_major and ext_major and base_major != ext_major:
    fail(
        f"Immich CNPG image is PG{base_major} ({image_name}) but vchord extension image is "
        f"PG{ext_major} ({ext_ref}); they must target the same PostgreSQL major. "
        "Follow docs/immich-postgres-upgrade.md."
    )

# The old tensorchord image uses in-image PG paths; the pgsty image uses the
# CNPG default layout (/lib and /share) and needs no path overrides.
if "tensorchord/vchord-scratch" in ext_ref and base_major:
    lib_paths = vchord.get("dynamic_library_path") or []
    ctl_paths = vchord.get("extension_control_path") or []
    if not any(f"/postgresql/{base_major}/" in str(p) for p in lib_paths):
        fail(
            "apps/immich/values.yaml: vchord-scratch needs dynamic_library_path "
            f"containing /usr/lib/postgresql/{base_major}/lib"
        )
    if not any(f"/postgresql/{base_major}" in str(p) for p in ctl_paths):
        fail(
            "apps/immich/values.yaml: vchord-scratch needs extension_control_path "
            f"containing /usr/share/postgresql/{base_major}/"
        )

for field in ("dynamic_library_path", "extension_control_path"):
    for path in vchord.get(field) or []:
        if not isinstance(path, str):
            continue
        m = re.search(r"/postgresql/(\d+)", path)
        if m and base_major and m.group(1) != base_major:
            fail(
                f"apps/immich/values.yaml: vchord {field} path {path!r} targets "
                f"PG{m.group(1)}, expected PG{base_major}"
            )

# Effective Renovate config for the Immich Postgres dependency:
# custom regex manager, docker datasource.
renovate = json.loads(Path("renovate.json").read_text())
pkg = "ghcr.io/cloudnative-pg/postgresql"
pkg_file = "apps/immich/values.yaml"


def rule_matches(rule, update_type):
    if "matchManagers" in rule and "regex" not in rule["matchManagers"]:
        return False
    if "matchDatasources" in rule and "docker" not in rule["matchDatasources"]:
        return False
    if "matchUpdateTypes" in rule and update_type not in rule["matchUpdateTypes"]:
        return False
    if "matchPackageNames" in rule and not matches_pattern(rule["matchPackageNames"], pkg):
        return False
    if "matchFileNames" in rule and not matches_pattern(rule["matchFileNames"], pkg_file, glob=True):
        return False
    return True


enabled = True
for rule in renovate.get("packageRules") or []:
    if not isinstance(rule, dict):
        continue
    if rule_matches(rule, "major") and "enabled" in rule:
        enabled = rule["enabled"]

if enabled is not False:
    fail(
        "renovate.json does not disable Postgres major updates for apps/immich/values.yaml "
        f"(effective enabled={enabled!r}); restore the immich exception packageRule."
    )

if ERRORS:
    for error in ERRORS:
        print(f"❌ immich-pg-guard: {error}", file=sys.stderr)
    sys.exit(1)

print(
    f"✅ immich-pg-guard: OK (CNPG PG{base_major} matches vchord PG{ext_major}; "
    "Renovate blocks Postgres major bumps for apps/immich/values.yaml)"
)
print(
    "ℹ️  Reminder: migrate Immich to a newer Postgres major only with a matching "
    "vchord image; checklist: docs/immich-postgres-upgrade.md"
)
PY
