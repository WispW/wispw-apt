#!/usr/bin/env bash
# Build the WispW APT repository from GitHub Releases.
#
# Release contract is documented in README.md.
# Pages keeps only the latest version of each (package, architecture);
# older versions remain available from their GitHub Release assets.
# Runs on the GitHub Actions Ubuntu runner; local runs need gh, jq,
# dpkg, dpkg-deb, apt-ftparchive, gpg, gpgv, gzip, awk and sha256sum.

set -euo pipefail

root=$(cd -- "$(dirname -- "$0")/.." && pwd)

target_repo=${TARGET_REPO:-${GITHUB_REPOSITORY:-WispW/wispw-apt}}
output_dir=${OUTPUT_DIR:-$root/public}
suite=${SUITE:-stable}
component=${COMPONENT:-main}
# Architectures that arch-specific packages must all ship in the same release.
supported_arches=${SUPPORTED_ARCHES:-amd64 arm64}
# Architectures for which APT clients probe an index. Every index contains the
# Architecture: all packages plus that architecture's own packages, so `apt
# update` never prints "doesn't support architecture".
client_arches=${CLIENT_ARCHES:-amd64 arm64 armhf i386 ppc64el s390x riscv64}
origin=${ORIGIN:-WispW}
label=${LABEL:-WispW APT}
keyring=${KEYRING:-$root/keyring/wispw-archive-keyring.gpg}

die() {
    printf 'build-repo: %s\n' "$1" >&2
    exit 1
}

for cmd in gh jq dpkg dpkg-deb apt-ftparchive gpg gpgv gzip awk sha256sum; do
    command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
done

[[ $target_repo =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || \
    die "invalid TARGET_REPO: $target_repo"
[[ -f $keyring ]] || die "keyring not found: $keyring"

case $output_dir in
    /*) ;;
    *) output_dir="$root/$output_dir" ;;
esac

[[ $output_dir != "/" && $output_dir != "$root" ]] || \
    die "refusing to clean unsafe output directory: $output_dir"

validate_arch_list() {
    local name=$1 value=$2 arch
    [[ -n $value ]] || die "$name must not be empty"
    for arch in $value; do
        [[ $arch =~ ^[a-z0-9][a-z0-9-]*$ ]] || \
            die "invalid architecture in $name: $arch"
        [[ $arch != all ]] || die "$name must not contain all"
    done
}

validate_arch_list SUPPORTED_ARCHES "$supported_arches"
validate_arch_list CLIENT_ARCHES "$client_arches"

workdir=$(mktemp -d)
trap 'rm -rf "$workdir"' EXIT

download_dir="$workdir/download"
selected_pool="$workdir/selected"
raw_packages="$workdir/Packages.raw"
packages="$workdir/Packages"
filename_map="$workdir/filename-map.tsv"

declare -A latest_version=()
declare -A latest_tag=()
declare -A latest_asset=()
declare -A latest_deb=()

rm -rf "$output_dir"
mkdir -p "$download_dir" "$selected_pool" "$output_dir/dists/$suite/$component/binary-all"

if [[ -n ${APT_GPG_KEY_ID:-} ]]; then
    key_id=$APT_GPG_KEY_ID
else
    key_id=$(gpg --batch --list-secret-keys --with-colons 2>/dev/null | \
        awk -F: '$1 == "fpr" { print $10; exit }')
fi
[[ $key_id ]] || die "no secret GPG key found (import one first)"

gpg_args=(--batch --yes --local-user "$key_id")
if [[ -n ${APT_GPG_PASSPHRASE:-} ]]; then
    gpg_args+=(--pinentry-mode loopback --passphrase "$APT_GPG_PASSPHRASE")
fi

releases=$(gh release list \
    --repo "$target_repo" \
    --limit 1000 \
    --json tagName,isDraft,isPrerelease)

mapfile -t tags < <(jq -r '
    .[]
    | select(.isDraft == false)
    | select(.isPrerelease == false)
    | .tagName
' <<< "$releases")

(( ${#tags[@]} > 0 )) || die "no published releases in $target_repo"

declare -A body_fields=()
body_block_count=0

parse_release_body() {
    local tag=$1 body=$2 line key value block=0 in_block=0
    body_fields=()
    body_block_count=0

    while IFS= read -r line || [[ -n $line ]]; do
        line=${line%$'\r'}
        if [[ $line =~ ^[[:space:]]*$ ]]; then
            in_block=0
            continue
        fi
        if (( ! in_block )); then
            block=$((block + 1))
            in_block=1
            body_block_count=$block
        fi
        if [[ $line =~ ^([A-Za-z][A-Za-z0-9-]*):[[:space:]]*(.*)$ ]]; then
            key=${BASH_REMATCH[1]}
            value=${BASH_REMATCH[2]}
            value=${value%"${value##*[![:space:]]}"}
            case $key in
                Package|Version|Architecture|SHA256) ;;
                *) die "$tag: unsupported release body field: $key" ;;
            esac
            if [[ -n ${body_fields["$block,$key"]+set} ]]; then
                die "$tag: duplicate release body field: $key in block $block"
            fi
            body_fields["$block,$key"]=$value
        else
            die "$tag: invalid release body line: $line"
        fi
    done <<< "$body"
}

for tag in "${tags[@]}"; do
    [[ $tag =~ ^[A-Za-z0-9._+-]+$ ]] || die "unsupported tag characters: $tag"

    release=$(gh release view "$tag" --repo "$target_repo" --json body,assets)

    mapfile -t deb_assets < <(jq -r '
        .assets[]
        | select(.name | endswith(".deb"))
        | .name
    ' <<< "$release")

    (( ${#deb_assets[@]} > 0 )) || \
        die "$tag: expected at least one .deb asset, found 0"

    for asset in "${deb_assets[@]}"; do
        [[ $asset =~ ^[A-Za-z0-9._+:~-]+\.deb$ ]] || \
            die "$tag: unsupported asset name: $asset"
    done

    release_dir="$download_dir/$tag"
    mkdir -p "$release_dir"

    declare -A release_arch_asset=()
    declare -a release_arches=()
    tag_package=''
    tag_version=''

    for asset in "${deb_assets[@]}"; do
        gh release download "$tag" \
            --repo "$target_repo" \
            --pattern "$asset" \
            --dir "$release_dir"

        deb="$release_dir/$asset"
        [[ -f $deb ]] || die "$tag: asset was not downloaded: $asset"

        package=$(dpkg-deb -f "$deb" Package)
        version=$(dpkg-deb -f "$deb" Version)
        deb_arch=$(dpkg-deb -f "$deb" Architecture)

        [[ $package =~ ^[a-z0-9][a-z0-9+.-]*$ ]] || \
            die "$tag: invalid Package: $package"
        [[ $version =~ ^[A-Za-z0-9.+:~-]+$ ]] || \
            die "$tag: invalid Version: $version"
        [[ $deb_arch =~ ^[a-z0-9][a-z0-9-]*$ ]] || \
            die "$tag: invalid Architecture: $deb_arch"

        if [[ -z $tag_package ]]; then
            tag_package=$package
            tag_version=$version
        else
            [[ $package == "$tag_package" && $version == "$tag_version" ]] || \
                die "$tag: all .deb assets must share Package and Version"
        fi

        expected_tag="${package}-v${version}"
        [[ $tag == "$expected_tag" ]] || \
            die "$tag: tag must be $expected_tag"

        expected_asset="${package}_${version}_${deb_arch}.deb"
        if [[ $asset == "$package.deb" ]]; then
            [[ $deb_arch == all ]] || \
                die "$tag: legacy asset $asset is only allowed for Architecture: all"
        else
            [[ $asset == "$expected_asset" ]] || \
                die "$tag: asset must be $expected_asset, got $asset"
        fi

        [[ -z ${release_arch_asset[$deb_arch]:-} ]] || \
            die "$tag: duplicate Architecture $deb_arch"
        release_arch_asset[$deb_arch]=$asset
        release_arches+=("$deb_arch")
    done

    package=$tag_package
    version=$tag_version

    if [[ -n ${release_arch_asset[all]:-} ]]; then
        (( ${#release_arches[@]} == 1 )) || \
            die "$tag: Architecture: all release must contain exactly one .deb asset"
    else
        for arch in $supported_arches; do
            [[ -n ${release_arch_asset[$arch]:-} ]] || \
                die "$tag: missing architecture: $arch"
        done
        for arch in "${release_arches[@]}"; do
            arch_supported=0
            for supported in $supported_arches; do
                if [[ $arch == "$supported" ]]; then
                    arch_supported=1
                    break
                fi
            done
            (( arch_supported )) || \
                die "$tag: unsupported architecture: $arch"
        done
    fi

    body=$(jq -r '.body // ""' <<< "$release")
    parse_release_body "$tag" "$body"

    (( body_block_count == ${#deb_assets[@]} )) || \
        die "$tag: release body has $body_block_count block(s) for ${#deb_assets[@]} .deb asset(s)"

    declare -A body_by_arch=()
    declare -a legacy_blocks=()

    for ((b = 1; b <= body_block_count; b++)); do
        body_package=${body_fields["$b,Package"]:-}
        body_version=${body_fields["$b,Version"]:-}
        body_arch=${body_fields["$b,Architecture"]:-}
        body_sha=${body_fields["$b,SHA256"]:-}

        [[ -n $body_package && -n $body_version && -n $body_sha ]] || \
            die "$tag: release body block $b is missing Package, Version or SHA256"
        [[ $body_package =~ ^[a-z0-9][a-z0-9+.-]*$ ]] || \
            die "$tag: release body block $b has invalid Package: $body_package"
        [[ $body_version =~ ^[A-Za-z0-9.+:~-]+$ ]] || \
            die "$tag: release body block $b has invalid Version: $body_version"

        body_sha=$(printf '%s' "$body_sha" | tr -d '[:space:]' | tr 'A-F' 'a-f')
        [[ $body_sha =~ ^[0-9a-f]{64}$ ]] || \
            die "$tag: release body block $b has invalid SHA256"
        body_fields["$b,SHA256"]=$body_sha

        if [[ -z $body_arch ]]; then
            legacy_blocks+=("$b")
        else
            [[ $body_arch =~ ^[a-z0-9][a-z0-9-]*$ ]] || \
                die "$tag: release body block $b has invalid Architecture: $body_arch"
            body_key="$body_package/$body_version/$body_arch"
            [[ -z ${body_by_arch[$body_key]+set} ]] || \
                die "$tag: duplicate release body block for $body_package $body_version $body_arch"
            body_by_arch[$body_key]=$b
        fi
    done

    for deb_arch in "${release_arches[@]}"; do
        asset=${release_arch_asset[$deb_arch]}
        deb="$release_dir/$asset"

        if [[ $asset == "$package.deb" ]]; then
            if [[ $deb_arch != all ]] || (( ${#deb_assets[@]} != 1 )); then
                die "$tag: legacy asset $asset is only allowed for a single Architecture: all package"
            fi
            if (( ${#body_by_arch[@]} != 0 )) || (( ${#legacy_blocks[@]} != 1 )); then
                die "$tag: legacy release body must be a single Package/Version/SHA256 block"
            fi
            b=${legacy_blocks[0]}
            [[ ${body_fields["$b,Package"]} == "$package" ]] || \
                die "$tag: release body Package does not match .deb control"
            [[ ${body_fields["$b,Version"]} == "$version" ]] || \
                die "$tag: release body Version does not match .deb control"
        else
            body_key="$package/$version/$deb_arch"
            [[ -n ${body_by_arch[$body_key]+set} ]] || \
                die "$tag: release body is missing block for $package $version $deb_arch"
            b=${body_by_arch[$body_key]}
        fi

        actual_sha=$(sha256sum "$deb" | awk '{print $1}')
        [[ ${body_fields["$b,SHA256"]} == "$actual_sha" ]] || \
            die "$tag: release body SHA256 does not match $asset"

        key="$package/$deb_arch"
        if [[ -z ${latest_version[$key]:-} ]] || \
            dpkg --compare-versions "$version" gt "${latest_version[$key]}"; then
            latest_version[$key]=$version
            latest_tag[$key]=$tag
            latest_asset[$key]=$asset
            latest_deb[$key]=$deb
        else
            printf 'skipping %s (%s %s), latest is %s\n' \
                "$tag" "$version" "$deb_arch" "${latest_version[$key]}"
        fi

        printf 'validated %s (%s %s %s)\n' "$tag" "$package" "$version" "$deb_arch"
    done
done

for key in "${!latest_version[@]}"; do
    package=${key%/*}
    deb_arch=${key#*/}
    tag=${latest_tag[$key]}
    asset=${latest_asset[$key]}
    deb=${latest_deb[$key]}
    relative_path="pool/$tag/$asset"

    install -d "$selected_pool/$tag" "$output_dir/pool/$tag"
    install -m 0644 "$deb" "$selected_pool/$tag/$asset"
    install -m 0644 "$deb" "$output_dir/pool/$tag/$asset"
    printf '%s\t%s\n' "./$tag/$asset" "$relative_path" >> "$filename_map"

    printf 'selected latest %s %s (%s %s)\n' \
        "$package" "${latest_version[$key]}" "$deb_arch" "$tag"
done

[[ -s $filename_map ]] || die "no packages selected for Pages"

(cd "$selected_pool" && apt-ftparchive packages .) > "$raw_packages"
[[ -s $raw_packages ]] || die "apt-ftparchive produced an empty Packages file"

awk -F '\t' '
    NR == FNR { urls[$1] = $2; next }
    /^Filename: / {
        path = substr($0, 11)
        if (!(path in urls)) {
            printf "build-repo: no release URL for %s\n", path > "/dev/stderr"
            exit 1
        }
        print "Filename: " urls[path]
        next
    }
    { print }
' "$filename_map" "$raw_packages" > "$packages"

filter_packages() {
    local input=$1 output=$2 target_arch=$3
    awk -v target="$target_arch" '
        BEGIN { RS = ""; ORS = "\n\n" }
        {
            stanza_arch = ""
            count = split($0, lines, "\n")
            for (i = 1; i <= count; i++) {
                if (lines[i] ~ /^Architecture:[[:space:]]/) {
                    stanza_arch = lines[i]
                    sub(/^Architecture:[[:space:]]*/, "", stanza_arch)
                    break
                }
            }
            if (stanza_arch == "") {
                print "build-repo: Packages stanza is missing Architecture" > "/dev/stderr"
                exit 1
            }
            if (target == "all") {
                if (stanza_arch == "all") print $0
            } else if (stanza_arch == "all" || stanza_arch == target) {
                print $0
            }
        }
    ' "$input" > "$output"
}

publish_index() {
    local index_arch=$1 file=$2
    local dir="$output_dir/dists/$suite/$component/binary-$index_arch"
    install -d "$dir"
    install -m 0644 "$file" "$dir/Packages"
    gzip -9 -n -c "$file" > "$dir/Packages.gz"
}

declare -a arch_list=()
declare -A seen_arches=()
add_arch() {
    local candidate=$1
    [[ $candidate == all ]] && return 0
    [[ $candidate =~ ^[a-z0-9][a-z0-9-]*$ ]] || \
        die "invalid architecture: $candidate"
    if [[ -z ${seen_arches[$candidate]:-} ]]; then
        seen_arches[$candidate]=1
        arch_list+=("$candidate")
    fi
}

for arch in $client_arches $supported_arches; do
    add_arch "$arch"
done
for key in "${!latest_version[@]}"; do
    add_arch "${key#*/}"
done

all_packages="$workdir/Packages.all"
filter_packages "$packages" "$all_packages" all
publish_index all "$all_packages"

for arch in "${arch_list[@]}"; do
    index_file="$workdir/Packages.$arch"
    filter_packages "$packages" "$index_file" "$arch"
    publish_index "$arch" "$index_file"
done

architectures="all"
for arch in "${arch_list[@]}"; do
    architectures+=" $arch"
done

apt-ftparchive \
    -o "APT::FTPArchive::Release::Origin=$origin" \
    -o "APT::FTPArchive::Release::Label=$label" \
    -o "APT::FTPArchive::Release::Suite=$suite" \
    -o "APT::FTPArchive::Release::Codename=$suite" \
    -o "APT::FTPArchive::Release::Architectures=$architectures" \
    -o "APT::FTPArchive::Release::Components=$component" \
    -o "APT::FTPArchive::Release::Description=$label" \
    release "$output_dir/dists/$suite" > "$output_dir/dists/$suite/Release"

gpg "${gpg_args[@]}" \
    --clearsign \
    --output "$output_dir/dists/$suite/InRelease" \
    "$output_dir/dists/$suite/Release"

gpg "${gpg_args[@]}" \
    --detach-sign --armor \
    --output "$output_dir/dists/$suite/Release.gpg" \
    "$output_dir/dists/$suite/Release"

gpgv --keyring "$keyring" \
    "$output_dir/dists/$suite/InRelease" >/dev/null

install -m 0644 "$keyring" "$output_dir/wispw-archive-keyring.gpg"
keyring_asc=${keyring%.gpg}.asc
if [[ $keyring == *.gpg && -f $keyring_asc ]]; then
    install -m 0644 "$keyring_asc" "$output_dir/wispw-archive-keyring.asc"
fi

if [[ ! -f "$root/site/index.html" ]]; then
    die "missing site/index.html"
fi
cp -a "$root/site/." "$output_dir/"

printf 'repository generated at %s\n' "$output_dir"
printf 'suite=%s component=%s\n' "$suite" "$component"
printf 'architectures: %s\n' "$architectures"
printf 'supported package architectures: %s\n' "$supported_arches"
printf 'packages: %s\n' "$(grep -c '^Package: ' "$packages")"
