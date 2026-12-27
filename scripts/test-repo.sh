#!/usr/bin/env bash
# Smoke-test a generated APT repository against clean Debian/Ubuntu images.
#
# Usage:
#   scripts/test-repo.sh [public-dir]
#
# Environment:
#   PACKAGE           package to install. Default: hostnamefetch
#   CHECK_COMMAND     command run in the container after install.
#                     Default: "$PACKAGE --version"
#   HOST_URL          URL used inside containers. Default: http://127.0.0.1:8000
#   PORT              local HTTP port. Default: 8000
#   IMAGES            space-separated Docker images.
#   DOCKER_PLATFORM   optional docker --platform value for manual cross-arch runs
#   REQUIRED_ARCHES   architectures expected in the repository.
#                     Default: "all amd64 arm64"

set -euo pipefail

root=$(cd -- "$(dirname -- "$0")/.." && pwd)
public_dir=${1:-$root/public}
package=${PACKAGE:-hostnamefetch}
check_command=${CHECK_COMMAND:-}
host_url=${HOST_URL:-http://127.0.0.1:8000}
port=${PORT:-8000}
images=${IMAGES:-"debian:12 debian:13 ubuntu:22.04 ubuntu:24.04 ubuntu:26.04"}
required_arches=${REQUIRED_ARCHES:-"all amd64 arm64"}

die() {
    printf 'test-repo: %s\n' "$1" >&2
    exit 1
}

[[ -f "$public_dir/dists/stable/InRelease" ]] || die "missing InRelease"
[[ -f "$public_dir/dists/stable/Release" ]] || die "missing Release"
[[ -f "$public_dir/dists/stable/Release.gpg" ]] || die "missing Release.gpg"
[[ -f "$public_dir/wispw-archive-keyring.gpg" ]] || die "missing public key"

command -v gpgv >/dev/null 2>&1 || die "gpgv is required"
command -v python3 >/dev/null 2>&1 || die "python3 is required"
command -v docker >/dev/null 2>&1 || die "docker is required"

gpgv --keyring "$root/keyring/wispw-archive-keyring.gpg" \
    "$public_dir/dists/stable/InRelease" >/dev/null
gpgv --keyring "$root/keyring/wispw-archive-keyring.gpg" \
    "$public_dir/dists/stable/Release.gpg" \
    "$public_dir/dists/stable/Release" >/dev/null

read -r -a required_arch_list <<< "$required_arches"
python3 - "$public_dir" "${required_arch_list[@]}" <<'PY'
import gzip
import hashlib
import os
import re
import sys


def fail(message):
    print("test-repo: " + message, file=sys.stderr)
    sys.exit(1)


def parse_stanzas(text):
    stanzas = []
    current = {}
    current_key = None
    for raw_line in text.splitlines():
        line = raw_line.rstrip("\r")
        if not line.strip():
            if current:
                stanzas.append(current)
                current = {}
                current_key = None
            continue
        if line[0] in " \t" and current_key:
            current[current_key] += "\n" + line.strip()
            continue
        match = re.match(r"^([^:]+):\s*(.*)$", line)
        if not match:
            fail("invalid Packages line: " + line)
        current_key = match.group(1)
        current[current_key] = match.group(2)
    if current:
        stanzas.append(current)
    return stanzas


public_dir = sys.argv[1]
required_arches = sys.argv[2:]

release_path = os.path.join(public_dir, "dists/stable/Release")
with open(release_path, encoding="utf-8") as handle:
    release_text = handle.read()
match = re.search(r"^Architectures:\s*(.+)$", release_text, re.M)
if not match:
    fail("Release is missing Architectures")
arches = match.group(1).split()
if len(arches) != len(set(arches)):
    fail("Release Architectures contains duplicates")
if "all" not in arches:
    fail("Release Architectures is missing all")
for required in required_arches:
    if required not in arches:
        fail("Release Architectures is missing " + required)

indexes = {}
for arch in arches:
    packages_path = os.path.join(
        public_dir, "dists/stable/main/binary-" + arch + "/Packages"
    )
    gz_path = packages_path + ".gz"
    if not os.path.isfile(packages_path):
        fail("missing " + packages_path)
    if not os.path.isfile(gz_path):
        fail("missing " + gz_path)
    with open(packages_path, "rb") as handle:
        data = handle.read()
    with gzip.open(gz_path, "rb") as handle:
        gz_data = handle.read()
    if data != gz_data:
        fail("Packages.gz does not match Packages for " + arch)

    entries = {}
    for stanza in parse_stanzas(data.decode("utf-8")):
        for field in ("Package", "Version", "Architecture", "Filename"):
            if not stanza.get(field):
                fail("binary-" + arch + " stanza is missing " + field)
        key = (stanza["Package"], stanza["Version"], stanza["Architecture"])
        if key in entries:
            fail("binary-" + arch + " has duplicate entry for " + "/".join(key))
        entries[key] = stanza
    indexes[arch] = entries

for key, stanza in indexes["all"].items():
    if stanza["Architecture"] != "all":
        fail("binary-all contains non-all package " + "/".join(key))

all_keys = set(indexes["all"])
for arch in arches:
    if arch == "all":
        continue
    entries = indexes[arch]
    present_all = {
        key
        for key, stanza in entries.items()
        if stanza["Architecture"] == "all"
    }
    if present_all != all_keys:
        missing = sorted(all_keys - present_all)
        extra = sorted(present_all - all_keys)
        fail(
            "binary-"
            + arch
            + " Architecture: all entries mismatch (missing="
            + str(missing)
            + ", extra="
            + str(extra)
            + ")"
        )
    for key, stanza in entries.items():
        if stanza["Architecture"] not in ("all", arch):
            fail(
                "binary-"
                + arch
                + " contains "
                + stanza["Architecture"]
                + " package "
                + key[0]
            )

checked_files = set()
for entries in indexes.values():
    for stanza in entries.values():
        filename = stanza["Filename"]
        if not filename.startswith("pool/") or ".." in filename.split("/"):
            fail("unsafe Filename: " + filename)
        if filename in checked_files:
            continue
        file_path = os.path.join(public_dir, filename)
        if not os.path.isfile(file_path):
            fail("missing pool file: " + filename)
        expected_sha = stanza.get("SHA256", "").lower()
        if not expected_sha:
            fail("missing SHA256 field for " + filename)
        with open(file_path, "rb") as handle:
            actual_sha = hashlib.sha256(handle.read()).hexdigest()
        if actual_sha != expected_sha:
            fail("SHA256 mismatch for " + filename)
        checked_files.add(filename)

arch_specific = {
    (key, stanza["Architecture"])
    for arch in arches
    if arch != "all"
    for key, stanza in indexes[arch].items()
    if stanza["Architecture"] != "all"
}
print(
    "index check passed: "
    + str(len(arches))
    + " architectures, "
    + str(len(indexes["all"]))
    + " all package(s), "
    + str(len(arch_specific))
    + " arch-specific package(s)"
)
PY

python3 -m http.server "$port" \
    --bind 127.0.0.1 \
    --directory "$public_dir" >/dev/null 2>&1 &
server_pid=$!
trap 'kill "$server_pid" 2>/dev/null || true' EXIT

docker_args=(run --rm --network host)
if [[ -n ${DOCKER_PLATFORM:-} ]]; then
    docker_args+=(--platform "$DOCKER_PLATFORM")
fi

for image in $images; do
    printf '\n== %s ==\n' "$image"
    docker "${docker_args[@]}" \
        -e DEBIAN_FRONTEND=noninteractive \
        -e HOST_URL="$host_url" \
        -e PACKAGE="$package" \
        -e CHECK_COMMAND="$check_command" \
        "$image" \
        bash -c '
            set -eux
            set -o pipefail
            apt-get update -qq
            apt-get install -y -qq --no-install-recommends ca-certificates curl

            install -d -m 0755 /etc/apt/keyrings
            curl -fsSL --retry 5 --retry-delay 1 --retry-connrefused \
                "$HOST_URL/wispw-archive-keyring.gpg" \
                -o /etc/apt/keyrings/wispw.gpg

            printf "deb [signed-by=/etc/apt/keyrings/wispw.gpg] %s stable main\n" \
                "$HOST_URL" > /etc/apt/sources.list.d/wispw.list

            apt-get update -q 2>&1 | tee /tmp/apt-update.log
            if grep -q "Skipping acquire" /tmp/apt-update.log; then
                echo "apt update warned about an unsupported architecture" >&2
                exit 1
            fi
            apt-cache policy "$PACKAGE"
            apt-get install -y -qq --no-install-recommends "$PACKAGE"
            dpkg-query -W -f="\${Status}\n" "$PACKAGE" | grep -qx "install ok installed"
            if [ -n "${CHECK_COMMAND:-}" ]; then
                bash -c "$CHECK_COMMAND"
            else
                "$PACKAGE" --version
            fi
        '
done

printf '\nall repository tests passed\n'
