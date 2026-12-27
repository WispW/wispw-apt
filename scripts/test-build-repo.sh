#!/usr/bin/env bash
# Offline tests for scripts/build-repo.sh.
#
# Uses a fake gh CLI, an ephemeral GPG key and synthetic .deb packages so
# release validation and multi-architecture index generation can be tested
# without touching GitHub or the production signing key.

set -euo pipefail

root=$(cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

fail() {
    printf 'test-build-repo: FAIL: %s\n' "$1" >&2
    exit 1
}

pass() {
    printf 'ok - %s\n' "$1"
}

for cmd in dpkg-deb apt-ftparchive gpg gpgv gzip jq awk sha256sum; do
    command -v "$cmd" >/dev/null 2>&1 || \
        fail "required command not found: $cmd"
done

export GNUPGHOME="$work/gnupg"
mkdir -p "$GNUPGHOME"
chmod 700 "$GNUPGHOME"

cat > "$work/gpg-batch" <<'EOF'
%no-protection
Key-Type: RSA
Key-Length: 2048
Key-Usage: sign
Name-Real: WispW Test
Name-Email: test@wispw.invalid
Expire-Date: 0
%commit
EOF
gpg --batch --gen-key "$work/gpg-batch" >/dev/null 2>&1
key_id=$(gpg --batch --list-secret-keys --with-colons 2>/dev/null | \
    awk -F: '$1 == "fpr" { print $10; exit }')
[[ -n $key_id ]] || fail "failed to create test GPG key"
keyring="$work/keyring.gpg"
gpg --batch --export "$key_id" > "$keyring" 2>/dev/null

mkdir -p "$work/bin" "$work/fixtures" "$work/assets" "$work/build"
cat > "$work/bin/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

fixture_dir=${MOCK_GH_DIR:?MOCK_GH_DIR is not set}
command_name=${1:-}
shift || true
[[ $command_name == release ]] || {
    printf 'fake gh: unsupported command: %s\n' "$command_name" >&2
    exit 1
}

action=${1:-}
shift || true
case $action in
    list)
        cat "$fixture_dir/releases.json"
        ;;
    view)
        tag=${1:-}
        [[ -n $tag ]] || { echo "fake gh: missing tag" >&2; exit 1; }
        cat "$fixture_dir/$tag/release.json"
        ;;
    download)
        tag=${1:-}
        shift || true
        pattern=''
        dir=''
        while (( $# > 0 )); do
            case $1 in
                --repo) shift 2 ;;
                --pattern) pattern=${2:-}; shift 2 ;;
                --dir) dir=${2:-}; shift 2 ;;
                *) shift ;;
            esac
        done
        [[ -n $tag && -n $pattern && -n $dir ]] || {
            echo "fake gh: invalid download arguments" >&2
            exit 1
        }
        src="$fixture_dir/$tag/$pattern"
        [[ -f $src ]] || { echo "fake gh: missing asset: $src" >&2; exit 1; }
        mkdir -p "$dir"
        cp "$src" "$dir/$pattern"
        ;;
    *)
        printf 'fake gh: unsupported release action: %s\n' "$action" >&2
        exit 1
        ;;
esac
EOF
chmod +x "$work/bin/gh"
export MOCK_GH_DIR="$work/fixtures"
export PATH="$work/bin:$PATH"

make_deb() {
    local out=$1 package=$2 version=$3 arch=$4
    local dir="$work/build/${package}_${version}_${arch}"
    rm -rf "$dir"
    mkdir -p "$dir/DEBIAN"
    cat > "$dir/DEBIAN/control" <<EOF
Package: $package
Version: $version
Architecture: $arch
Maintainer: WispW Test <test@wispw.invalid>
Description: synthetic test package
EOF
    dpkg-deb --root-owner-group -b "$dir" "$out" >/dev/null 2>&1
}

sha256_of() {
    sha256sum "$1" | awk '{print $1}'
}

legacy_block() {
    local package=$1 version=$2 deb=$3
    printf 'Package: %s\nVersion: %s\nSHA256: %s\n' \
        "$package" "$version" "$(sha256_of "$deb")"
}

arch_block() {
    local package=$1 version=$2 arch=$3 deb=$4
    printf 'Package: %s\nVersion: %s\nArchitecture: %s\nSHA256: %s\n' \
        "$package" "$version" "$arch" "$(sha256_of "$deb")"
}

declare -a fixture_tags=()

reset_fixture() {
    rm -rf "$work/fixtures"
    mkdir -p "$work/fixtures"
    fixture_tags=()
}

add_release() {
    local tag=$1 body=$2
    shift 2
    local dir="$work/fixtures/$tag"
    mkdir -p "$dir"
    local assets='[]'
    local asset name
    for asset in "$@"; do
        name=$(basename "$asset")
        cp "$asset" "$dir/$name"
        assets=$(jq --arg name "$name" '. + [{name: $name}]' <<< "$assets")
    done
    jq -n --arg tag "$tag" --arg body "$body" --argjson assets "$assets" \
        '{tagName: $tag, body: $body, assets: $assets}' > "$dir/release.json"
    fixture_tags+=("$tag")
}

finish_fixture() {
    local entries='[]' tag
    for tag in "${fixture_tags[@]}"; do
        entries=$(jq --arg tag "$tag" \
            '. + [{tagName: $tag, isDraft: false, isPrerelease: false}]' \
            <<< "$entries")
    done
    printf '%s\n' "$entries" > "$work/fixtures/releases.json"
}

build_log="$work/build.log"
current_out=''

run_build() {
    local out=$1
    : > "$build_log"
    TARGET_REPO=WispW/wispw-apt \
    OUTPUT_DIR="$out" \
    KEYRING="$keyring" \
    APT_GPG_KEY_ID="$key_id" \
    MOCK_GH_DIR="$work/fixtures" \
    PATH="$work/bin:$PATH" \
        "$root/scripts/build-repo.sh" >"$build_log" 2>&1
}

expect_success() {
    local name=$1
    current_out="$work/out-$name"
    if ! run_build "$current_out"; then
        cat "$build_log" >&2
        fail "$name: build failed"
    fi
    pass "$name"
}

expect_failure() {
    local name=$1 expected=$2
    if run_build "$work/fail-$name"; then
        cat "$build_log" >&2
        fail "$name: expected build to fail"
    fi
    if ! grep -qF -- "$expected" "$build_log"; then
        cat "$build_log" >&2
        fail "$name: expected error containing: $expected"
    fi
    pass "$name"
}

assert_contains() {
    local file=$1 pattern=$2 name=$3
    grep -qF -- "$pattern" "$file" || \
        fail "$name: missing '$pattern' in $file"
}

assert_not_contains() {
    local file=$1 pattern=$2 name=$3
    ! grep -qF -- "$pattern" "$file" || \
        fail "$name: unexpected '$pattern' in $file"
}

hf_old="$work/assets/hostnamefetch.deb"
hf_new="$work/assets/hostnamefetch_2026.12.1-1_all.deb"
client_122_amd64="$work/assets/wispwfrp-client_1.2.2-1_amd64.deb"
client_122_arm64="$work/assets/wispwfrp-client_1.2.2-1_arm64.deb"
client_123_amd64="$work/assets/wispwfrp-client_1.2.3-1_amd64.deb"
client_123_arm64="$work/assets/wispwfrp-client_1.2.3-1_arm64.deb"
client_123_armhf="$work/assets/wispwfrp-client_1.2.3-1_armhf.deb"

make_deb "$hf_old" hostnamefetch 2026.11.24.1-1 all
make_deb "$hf_new" hostnamefetch 2026.12.1-1 all
make_deb "$client_122_amd64" wispwfrp-client 1.2.2-1 amd64
make_deb "$client_122_arm64" wispwfrp-client 1.2.2-1 arm64
make_deb "$client_123_amd64" wispwfrp-client 1.2.3-1 amd64
make_deb "$client_123_arm64" wispwfrp-client 1.2.3-1 arm64
make_deb "$client_123_armhf" wispwfrp-client 1.2.3-1 armhf

# 1. Legacy all package plus multi-arch package, including an older version.
reset_fixture
add_release "hostnamefetch-v2026.11.24.1-1" \
    "$(legacy_block hostnamefetch 2026.11.24.1-1 "$hf_old")" \
    "$hf_old"
body_123="$(arch_block wispwfrp-client 1.2.3-1 amd64 "$client_123_amd64")"$'\n\n'"$(arch_block wispwfrp-client 1.2.3-1 arm64 "$client_123_arm64")"
add_release "wispwfrp-client-v1.2.3-1" "$body_123" \
    "$client_123_amd64" "$client_123_arm64"
body_122="$(arch_block wispwfrp-client 1.2.2-1 amd64 "$client_122_amd64")"$'\n\n'"$(arch_block wispwfrp-client 1.2.2-1 arm64 "$client_122_arm64")"
add_release "wispwfrp-client-v1.2.2-1" "$body_122" \
    "$client_122_amd64" "$client_122_arm64"
finish_fixture

expect_success multi-arch
out=$current_out
base="$out/dists/stable/main"

assert_contains "$base/binary-all/Packages" "Filename: pool/hostnamefetch-v2026.11.24.1-1/hostnamefetch.deb" multi-arch
assert_not_contains "$base/binary-all/Packages" "Package: wispwfrp-client" multi-arch
assert_contains "$base/binary-amd64/Packages" "Filename: pool/hostnamefetch-v2026.11.24.1-1/hostnamefetch.deb" multi-arch
assert_contains "$base/binary-amd64/Packages" "Filename: pool/wispwfrp-client-v1.2.3-1/wispwfrp-client_1.2.3-1_amd64.deb" multi-arch
assert_not_contains "$base/binary-amd64/Packages" "wispwfrp-client_1.2.3-1_arm64.deb" multi-arch
assert_not_contains "$base/binary-amd64/Packages" "1.2.2-1" multi-arch
assert_contains "$base/binary-arm64/Packages" "Filename: pool/wispwfrp-client-v1.2.3-1/wispwfrp-client_1.2.3-1_arm64.deb" multi-arch
assert_not_contains "$base/binary-arm64/Packages" "wispwfrp-client_1.2.3-1_amd64.deb" multi-arch
assert_contains "$base/binary-armhf/Packages" "Package: hostnamefetch" multi-arch
assert_not_contains "$base/binary-armhf/Packages" "Package: wispwfrp-client" multi-arch
[[ ! -e "$out/pool/wispwfrp-client-v1.2.2-1" ]] || \
    fail "multi-arch: older package version should not be published"
grep -qF "skipping wispwfrp-client-v1.2.2-1" "$build_log" || \
    fail "multi-arch: expected older version to be skipped"

architectures=$(sed -n 's/^Architectures:[[:space:]]*//p' "$out/dists/stable/Release")
[[ $architectures == "all amd64 arm64 armhf i386 ppc64el s390x riscv64" ]] || \
    fail "multi-arch: unexpected Release Architectures: $architectures"
for arch in $architectures; do
    [[ -f "$base/binary-$arch/Packages" ]] || \
        fail "multi-arch: missing binary-$arch/Packages"
    [[ -f "$base/binary-$arch/Packages.gz" ]] || \
        fail "multi-arch: missing binary-$arch/Packages.gz"
    gzip -dc "$base/binary-$arch/Packages.gz" | \
        cmp -s - "$base/binary-$arch/Packages" || \
        fail "multi-arch: Packages.gz mismatch for $arch"
done
gpgv --keyring "$keyring" "$out/dists/stable/InRelease" >/dev/null 2>&1 || \
    fail "multi-arch: InRelease signature verification failed"
cmp -s "$keyring" "$out/wispw-archive-keyring.gpg" || \
    fail "multi-arch: published keyring does not match KEYRING"
[[ ! -e "$out/wispw-archive-keyring.asc" ]] || \
    fail "multi-arch: unexpected .asc keyring published for override KEYRING"
pass "multi-arch layout, indexes and signature"

# 2. New-style Architecture: all asset and four-field body.
reset_fixture
add_release "hostnamefetch-v2026.12.1-1" \
    "$(arch_block hostnamefetch 2026.12.1-1 all "$hf_new")" \
    "$hf_new"
finish_fixture

expect_success new-style-all
out=$current_out
base="$out/dists/stable/main"
assert_contains "$base/binary-all/Packages" "Filename: pool/hostnamefetch-v2026.12.1-1/hostnamefetch_2026.12.1-1_all.deb" new-style-all
assert_contains "$base/binary-amd64/Packages" "Filename: pool/hostnamefetch-v2026.12.1-1/hostnamefetch_2026.12.1-1_all.deb" new-style-all
pass "new-style all package index contents"

# 3. Missing required architecture.
reset_fixture
add_release "wispwfrp-client-v1.2.3-1" \
    "$(arch_block wispwfrp-client 1.2.3-1 amd64 "$client_123_amd64")" \
    "$client_123_amd64"
finish_fixture
expect_failure missing-arch "missing architecture: arm64"

# 4. Architecture outside SUPPORTED_ARCHES.
reset_fixture
body_extra="$(arch_block wispwfrp-client 1.2.3-1 amd64 "$client_123_amd64")"$'\n\n'"$(arch_block wispwfrp-client 1.2.3-1 arm64 "$client_123_arm64")"$'\n\n'"$(arch_block wispwfrp-client 1.2.3-1 armhf "$client_123_armhf")"
add_release "wispwfrp-client-v1.2.3-1" "$body_extra" \
    "$client_123_amd64" "$client_123_arm64" "$client_123_armhf"
finish_fixture
expect_failure unsupported-arch "unsupported architecture: armhf"

# 5. SHA256 mismatch.
reset_fixture
wrong_sha=$(printf '0%.0s' {1..64})
body_bad_sha="$(arch_block wispwfrp-client 1.2.3-1 amd64 "$client_123_amd64")"$'\n\n'"Package: wispwfrp-client
Version: 1.2.3-1
Architecture: arm64
SHA256: $wrong_sha
"
add_release "wispwfrp-client-v1.2.3-1" "$body_bad_sha" \
    "$client_123_amd64" "$client_123_arm64"
finish_fixture
expect_failure sha-mismatch "SHA256 does not match"

# 6. Tag does not match package/version.
reset_fixture
add_release "wispwfrp-client-v9.9.9-1" "$body_123" \
    "$client_123_amd64" "$client_123_arm64"
finish_fixture
expect_failure tag-mismatch "tag must be wispwfrp-client-v1.2.3-1"

# 7. Asset name does not follow <package>_<version>_<arch>.deb.
reset_fixture
bad_named="$work/assets/wispwfrp-client_1.2.3-1_x86_64.deb"
cp "$client_123_amd64" "$bad_named"
add_release "wispwfrp-client-v1.2.3-1" "$body_123" \
    "$bad_named" "$client_123_arm64"
finish_fixture
expect_failure asset-name "asset must be wispwfrp-client_1.2.3-1_amd64.deb"

# 8. Missing release body block for one attachment.
reset_fixture
add_release "wispwfrp-client-v1.2.3-1" \
    "$(arch_block wispwfrp-client 1.2.3-1 amd64 "$client_123_amd64")" \
    "$client_123_amd64" "$client_123_arm64"
finish_fixture
expect_failure missing-block "release body has 1 block(s) for 2 .deb asset(s)"

printf 'all build-repo tests passed\n'
