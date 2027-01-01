#!/bin/bash
set -Eeuo pipefail

##
# Configuration
##

OPENSSH_VERSION="10.7p2"
OPENSSH_SHA256="16f91007ae0b9730bafaa2d5f2ecf085e03e815d2c4283c325b4bfbb20d12460"
OPENSSH_SIGNING_KEY="7168B983815A5EEF59A4ADFD2A3F414E736060BA" # Damien Miller
OPENSSH_BASE_URL="https://cdn.openbsd.org/pub/OpenBSD/OpenSSH"
DEB_REVISION="1"
PACKAGE="openssh-local"
STATE_DIR="/var/lib/openssh-local"

# These binaries are optimized for this machine. Keep libcrypto dynamically
# linked so distribution OpenSSL security updates continue to take effect.
BUILD_CFLAGS="-O2 -march=native -mtune=native -flto=auto -fPIE -fstack-protector-strong -fstack-clash-protection -fcf-protection=full -Wformat -Werror=format-security"
BUILD_CPPFLAGS="-D_FORTIFY_SOURCE=2"
BUILD_LDFLAGS="-flto=auto -pie -Wl,-z,relro,-z,now,-z,noexecstack,-z,separate-code"

BINARIES=(
	/usr/bin/ssh
	/usr/bin/scp
	/usr/bin/sftp
	/usr/bin/ssh-add
	/usr/bin/ssh-agent
	/usr/bin/ssh-keygen
	/usr/bin/ssh-keyscan
	/usr/sbin/sshd
	/usr/lib/openssh/sshd-session
	/usr/lib/openssh/sshd-auth
	/usr/lib/openssh/sftp-server
	/usr/lib/openssh/ssh-keysign
	/usr/lib/openssh/ssh-pkcs11-helper
	/usr/lib/openssh/ssh-sk-helper
)

WORKDIR=""
ROLLBACK_DEB=""
INSTALL_STARTED=0

export PATH=/usr/sbin:/usr/bin:/sbin:/bin
export LC_ALL=C
umask 077

##
# Logging and downloads
##

function print_log() {
	printf '\n[i] %s\n' "$*"
}

function die() {
	printf '\nERROR: %s\n' "$*" >&2

	exit 1
}

function download() {
	curl --fail --show-error --silent --location --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --connect-timeout 30 --max-time 600 --output "$2" "$1"
}

##
# Service verification and rollback
##

function verify_daemon() {
	local pid

	if ! systemctl is-active --quiet ssh.service; then
		return 1
	fi

	if ! pid=$(systemctl show --property=MainPID --value ssh.service); then
		return 1
	fi

	if [[ ! "$pid" =~ ^[1-9][0-9]*$ ]]; then
		return 1
	fi

	[[ "/proc/$pid/exe" -ef /usr/sbin/sshd ]]
}

function finish() {
	local status=$?
	local restored=0

	trap - EXIT INT TERM
	set +e

	if (( INSTALL_STARTED )); then
		print_log "Installation failed; restoring the previous OpenSSH binaries."

		if [[ -n "$ROLLBACK_DEB" ]]; then
			if dpkg --install "$ROLLBACK_DEB"; then
				restored=1
			fi
		else
			if dpkg --remove "$PACKAGE"; then
				restored=1
			fi
		fi

		if (( restored )) && /usr/sbin/sshd -t && systemctl restart ssh.service && verify_daemon; then
			print_log "Rollback completed and the previous SSH daemon is active."
		else
			printf '\nERROR: Automatic rollback failed. Keep this session open and repair SSH from this session or the console.\n' >&2
		fi

		status=1
	fi

	if [[ -n "$WORKDIR" ]]; then
		print_log "Build artifacts and log retained in $WORKDIR"
	fi

	exit "$status"
}

##
# Binary verification
##

function verify_elf() {
	local binary=$1 header program dynamic symbols linkage

	header=$(readelf --file-header --wide "$binary")
	program=$(readelf --program-headers --wide "$binary")
	dynamic=$(readelf --dynamic --wide "$binary")
	symbols=$(readelf --dyn-syms --wide "$binary")
	linkage=$(ldd "$binary")

	if ! grep -Eq 'Type:[[:space:]]+DYN' <<< "$header"; then
		die "$binary is not PIE."
	fi

	if ! grep -q 'GNU_RELRO' <<< "$program"; then
		die "$binary lacks RELRO."
	fi

	if ! grep -Eq 'GNU_STACK[[:space:]].*[[:space:]]RW[[:space:]]' <<< "$program"; then
		die "$binary has an executable or missing stack declaration."
	fi

	if ! grep -Eq 'BIND_NOW|FLAGS.*NOW' <<< "$dynamic"; then
		die "$binary lacks immediate binding."
	fi

	if grep -Eq '\((RPATH|RUNPATH|TEXTREL)\)' <<< "$dynamic"; then
		die "$binary has an unsafe runtime path or text relocations."
	fi

	if ! grep -q '__stack_chk_fail' <<< "$symbols"; then
		die "$binary lacks stack protection."
	fi

	if grep -q 'not found' <<< "$linkage"; then
		die "$binary has unresolved libraries."
	fi
}

function verify_versions() {
	local prefix=$1 client server

	client=$("$prefix/usr/bin/ssh" -V 2>&1)
	server=$("$prefix/usr/sbin/sshd" -V 2>&1)

	if [[ "$client" != "OpenSSH_${OPENSSH_VERSION}, "* ]]; then
		die "Unexpected client version: $client"
	fi

	if [[ "$server" != "OpenSSH_${OPENSSH_VERSION}, "* ]]; then
		die "Unexpected server version: $server"
	fi

	printf '%s\n%s\n' "$client" "$server"
}

##
# Platform and service preflight
##

if [[ "$EUID" -ne 0 ]]; then
	die "Run this script as root."
fi

if [[ $# -ne 0 ]]; then
	die "This script takes no arguments; edit the pinned configuration above."
fi

unset ID VERSION_CODENAME
# shellcheck source=/dev/null
. /etc/os-release

if [[ "$ID" != debian && "$ID" != ubuntu ]]; then
	die "Only Debian and Ubuntu are supported."
fi

if [[ "$(dpkg --print-architecture)" != amd64 ]]; then
	die "Only amd64 is supported."
fi

if [[ ! "${VERSION_CODENAME:-}" =~ ^[a-z0-9]+$ ]]; then
	die "Missing or invalid distribution codename."
fi

DEB_VERSION="${OPENSSH_VERSION}-${DEB_REVISION}~${VERSION_CODENAME}"

for dependency in openssh-client openssh-server openssh-sftp-server; do
	if [[ "$(dpkg-query --show --showformat='${Status}' "$dependency")" != 'install ok installed' ]]; then
		die "Install and configure $dependency before running this script."
	fi
done

if ! systemctl is-active --quiet ssh.service; then
	die "An active ssh.service is required."
fi

if systemctl is-active --quiet ssh.socket || systemctl is-enabled --quiet ssh.socket 2>/dev/null; then
	die "Upstream OpenSSH does not support distribution socket activation. Switch to ssh.service with ssh.socket disabled and inactive before running this script."
fi

if [[ "$(systemctl show --property=KillMode --value ssh.service)" != process ]]; then
	die "ssh.service must use KillMode=process to preserve existing sessions during restart."
fi

if ! verify_daemon; then
	die "ssh.service is not running /usr/sbin/sshd."
fi

if ! sshd_uid=$(id -u sshd) || [[ "$sshd_uid" -eq 0 ]]; then
	die "A non-root sshd privilege-separation account is required."
fi

/usr/sbin/sshd -t

##
# Build workspace and logging
##

if [[ -L "$STATE_DIR" ]]; then
	die "$STATE_DIR must not be a symlink."
fi

if [[ ! -e "$STATE_DIR" ]]; then
	install -d -m 0700 -o root -g root "$STATE_DIR"
fi

if [[ ! -d "$STATE_DIR" || "$(stat -c '%u:%g:%a' "$STATE_DIR")" != 0:0:700 ]]; then
	die "$STATE_DIR must be a root-owned directory with mode 0700."
fi

exec 9>"$STATE_DIR/build.lock"

if ! flock --nonblock 9; then
	die "Another OpenSSH build is already running."
fi

WORKDIR=$(mktemp -d /var/tmp/build-openssh.XXXXXXXX)
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
exec > >(tee "$WORKDIR/build.log") 2>&1

print_log "Building OpenSSH $OPENSSH_VERSION for $VERSION_CODENAME/amd64. Keep this SSH session open until a separate login succeeds."

##
# Previous installation checkpoint
##

previous_status=$(dpkg-query --show --showformat='${Status}' "$PACKAGE" 2>/dev/null || true)
if [[ "$previous_status" == 'install ok installed' ]]; then
	if [[ ! -f "$STATE_DIR/current.deb" || -L "$STATE_DIR/current.deb" ]]; then
		die "The cached rollback package is missing."
	fi

	(
		cd "$STATE_DIR"
		sha256sum --check --strict current.sha256
	)

	previous_version=$(dpkg-query --show --showformat='${Version}' "$PACKAGE")

	if [[ "$(dpkg-deb --field "$STATE_DIR/current.deb" Package)" != "$PACKAGE" ]]; then
		die "Wrong rollback package."
	fi

	if [[ "$(dpkg-deb --field "$STATE_DIR/current.deb" Architecture)" != amd64 ]]; then
		die "Wrong rollback architecture."
	fi

	if [[ "$(dpkg-deb --field "$STATE_DIR/current.deb" Version)" != "$previous_version" ]]; then
		die "The cached rollback version does not match the installed package."
	fi

	ROLLBACK_DEB="$WORKDIR/rollback.deb"
	cp -- "$STATE_DIR/current.deb" "$ROLLBACK_DEB"
elif [[ -n "$previous_status" && "$previous_status" != 'deinstall ok config-files' && "$previous_status" != 'unknown ok not-installed' ]]; then
	die "Repair the existing $PACKAGE package state first: $previous_status"
fi

##
# Build dependencies
##

print_log "Installing build dependencies."

apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install --yes --no-install-recommends \
	build-essential binutils ca-certificates curl gnupg gpgv pkg-config python3 \
	libssl-dev zlib1g-dev libpam0g-dev libedit-dev libfido2-dev \
	libkrb5-dev libselinux1-dev libaudit-dev

##
# Source download and signature verification
##

archive="$WORKDIR/openssh-${OPENSSH_VERSION}.tar.gz"
download "$OPENSSH_BASE_URL/portable/openssh-${OPENSSH_VERSION}.tar.gz" "$archive"
download "$OPENSSH_BASE_URL/portable/openssh-${OPENSSH_VERSION}.tar.gz.asc" "$archive.asc"
download "$OPENSSH_BASE_URL/RELEASE_KEY.asc" "$WORKDIR/release-key.asc"
printf '%s  %s\n' "$OPENSSH_SHA256" "$archive" | sha256sum --check --strict

install -d -m 0700 "$WORKDIR/gnupg"
gpg --batch --no-options --homedir "$WORKDIR/gnupg" --import "$WORKDIR/release-key.asc"
gpg --batch --no-options --homedir "$WORKDIR/gnupg" --export "$OPENSSH_SIGNING_KEY" > "$WORKDIR/release-key.gpg"

if [[ ! -s "$WORKDIR/release-key.gpg" ]]; then
	die "The pinned signing key is absent."
fi

gpgv --homedir "$WORKDIR/gnupg" --keyring "$WORKDIR/release-key.gpg" --status-fd 3 "$archive.asc" "$archive" 3> "$WORKDIR/signature.status"

# The 10.7p2 tarball extracts to openssh-10.7p1.
source_version="${OPENSSH_VERSION/10.7p2/10.7p1}"

python3 - "$WORKDIR/signature.status" "$OPENSSH_SIGNING_KEY" "$archive" "$source_version" <<'PY'
import pathlib
import sys
import tarfile

status_file, fingerprint, archive, version = sys.argv[1:]
valid = []
rejected = {"BADSIG", "ERRSIG", "EXPSIG", "EXPKEYSIG", "REVKEYSIG", "KEYEXPIRED", "SIGEXPIRED"}

for line in pathlib.Path(status_file).read_text().splitlines():
	fields = line.split()
	if len(fields) < 2 or fields[0] != "[GNUPG:]":
		continue

	if fields[1] in rejected:
		raise SystemExit("Rejected release signature: " + fields[1])

	if fields[1] == "VALIDSIG":
		valid.append(fields)

# Accept only the pinned primary key (or its signing subkey) and SHA-2.
if len(valid) != 1 or len(valid[0]) != 12 or valid[0][11] != fingerprint or valid[0][9] not in {"8", "9", "10"}:
	raise SystemExit("Missing or unexpected release signature identity/digest")

root = "openssh-" + version
seen = set()

with tarfile.open(archive, "r:gz") as source:
	for entry in source:
		path = pathlib.PurePosixPath(entry.name)
		if path.is_absolute() or ".." in path.parts or not path.parts or path.parts[0] != root:
			raise SystemExit("Unsafe archive path: " + entry.name)

		if not (entry.isfile() or entry.isdir()) or entry.mode & 0o7000:
			raise SystemExit("Unsafe archive type or permissions: " + entry.name)

		if path in seen:
			raise SystemExit("Duplicate archive path: " + entry.name)

		seen.add(path)

print("Verified signing identity, SHA-2 signature, and archive paths/types.")
PY

tar --extract --gzip --file "$archive" --directory "$WORKDIR" --no-same-owner --no-same-permissions
SOURCE_DIR="$WORKDIR/openssh-${source_version}"
STAGE_DIR="$WORKDIR/stage"
PACKAGE_DIR="$WORKDIR/package"
DEB_FILE="$WORKDIR/${PACKAGE}_${DEB_VERSION}_amd64.deb"

##
# Hardened build and upstream unit tests
##

print_log "Configuring and compiling OpenSSH."

(
	cd "$SOURCE_DIR"

	# Do not inherit compiler wrappers, search paths, or make overrides.
	env -i PATH="$PATH" HOME="$WORKDIR" LC_ALL=C CC=gcc CFLAGS="$BUILD_CFLAGS" CPPFLAGS="$BUILD_CPPFLAGS" LDFLAGS="$BUILD_LDFLAGS" ./configure \
		--prefix=/usr \
		--sysconfdir=/etc/ssh \
		--libexecdir=/usr/lib/openssh \
		--with-pid-dir=/run \
		--with-privsep-path=/run/sshd \
		--with-privsep-user=sshd \
		--with-sandbox=seccomp_filter \
		--with-pam \
		--with-pam-service=sshd \
		--with-libedit \
		--with-security-key-builtin \
		--with-kerberos5 \
		--with-selinux \
		--with-audit=linux

	for feature in USE_PAM SANDBOX_SECCOMP_FILTER SYSTEMD_NOTIFY WITH_OPENSSL WITH_SELINUX USE_LINUX_AUDIT USE_LIBEDIT KRB5 GSSAPI; do
		if ! grep -qx "#define $feature 1" config.h; then
			die "Required feature $feature was not enabled."
		fi
	done

	for feature in ENABLE_PKCS11 ENABLE_SK ENABLE_SK_INTERNAL; do
		if ! grep -Eq "^#define $feature([[:space:]]|$)" config.h; then
			die "Required feature $feature was not enabled."
		fi
	done

	env -i PATH="$PATH" HOME="$WORKDIR" LC_ALL=C make --jobs="$(nproc)"
	env -i PATH="$PATH" HOME="$WORKDIR" LC_ALL=C make --jobs="$(nproc)" unit
	env -i PATH="$PATH" HOME="$WORKDIR" LC_ALL=C make DESTDIR="$STAGE_DIR" install-nosysconf
)

##
# Staged binary verification
##

verify_versions "$STAGE_DIR"
"$STAGE_DIR/usr/sbin/sshd" -t

for binary in "${BINARIES[@]}"; do
	verify_elf "$STAGE_DIR$binary"
done

readelf --dynamic --wide "$STAGE_DIR/usr/bin/ssh" > "$WORKDIR/client.dynamic"

if ! grep -Eq '\(NEEDED\).*\[libcrypto\.so\.' "$WORKDIR/client.dynamic"; then
	die "The client is not linked to the distribution libcrypto."
fi

##
# Package payload
##

print_log "Packaging binaries with reversible dpkg diversions."

# Overlay executables only. Distribution packages retain configuration,
# host keys, PAM policy, accounts and systemd units.
install -d -m 0755 "$PACKAGE_DIR/DEBIAN" "$PACKAGE_DIR/usr/share/doc/$PACKAGE" "$PACKAGE_DIR/usr/share/$PACKAGE"

for binary in "${BINARIES[@]}"; do
	mode=0755

	if [[ "$binary" == /usr/lib/openssh/ssh-keysign ]]; then
		mode=4711
	fi

	install -D -m "$mode" "$STAGE_DIR$binary" "$PACKAGE_DIR$binary"
done

install -m 0644 "$SOURCE_DIR/LICENCE" "$PACKAGE_DIR/usr/share/doc/$PACKAGE/copyright"

cat > "$PACKAGE_DIR/usr/share/$PACKAGE/build-info" <<EOF
OpenSSH $OPENSSH_VERSION
Source SHA256: $OPENSSH_SHA256
Signing key: $OPENSSH_SIGNING_KEY
CFLAGS: $BUILD_CFLAGS
CPPFLAGS: $BUILD_CPPFLAGS
LDFLAGS: $BUILD_LDFLAGS
EOF
chmod 0644 "$PACKAGE_DIR/usr/share/$PACKAGE/build-info"

##
# Package maintainer scripts
##

# Every overlaid file has one diversion, including helpers absent in older
# distribution releases. Distribution upgrades then update the saved copies.
printf '%s\n' '#!/bin/bash' 'set -Eeuo pipefail' 'paths=(' > "$PACKAGE_DIR/DEBIAN/preinst"
printf '\t%s\n' "${BINARIES[@]}" >> "$PACKAGE_DIR/DEBIAN/preinst"
cat >> "$PACKAGE_DIR/DEBIAN/preinst" <<'SH'
)

function fail() {
	printf '%s\n' "$*" >&2

	exit 1
}

case "$1" in
	install|upgrade)
		;;
	*)
		exit 0
		;;
esac

# Check every path before moving any distribution files.
for path in "${paths[@]}"; do
	owner=$(dpkg-divert --listpackage "$path")
	if [[ -n "$owner" ]]; then
		if [[ "$owner" != openssh-local || "$(dpkg-divert --truename "$path")" != "$path.openssh-distribution" ]]; then
			fail "Conflicting diversion: $path"
		fi

		continue
	fi

	if [[ -e "$path.openssh-distribution" || -L "$path.openssh-distribution" ]]; then
		fail "Backup path already exists: $path"
	fi

	if [[ -e "$path" || -L "$path" ]]; then
		ownership=$(dpkg-query --search "$path")
		if [[ ! "$ownership" =~ ^openssh-(client|server|sftp-server)(:amd64)?:\  ]]; then
			fail "Unmanaged executable: $path"
		fi
	fi
done

# Undo only diversions added by this invocation if installation fails early.
added=()

function undo() {
	local status=$?

	trap - EXIT

	if (( status != 0 )); then
		for path in "${added[@]}"; do
			if ! dpkg-divert --package openssh-local --remove --rename --divert "$path.openssh-distribution" "$path"; then
				printf 'Could not restore diversion: %s\n' "$path" >&2
			fi
		done
	fi

	exit "$status"
}

trap undo EXIT

for path in "${paths[@]}"; do
	if [[ -z "$(dpkg-divert --listpackage "$path")" ]]; then
		dpkg-divert --package openssh-local --add --rename --divert "$path.openssh-distribution" "$path"
		added+=("$path")
	fi
done
SH

printf '%s\n' '#!/bin/bash' 'set -Eeuo pipefail' 'paths=(' > "$PACKAGE_DIR/DEBIAN/postrm"
printf '\t%s\n' "${BINARIES[@]}" >> "$PACKAGE_DIR/DEBIAN/postrm"
cat >> "$PACKAGE_DIR/DEBIAN/postrm" <<'SH'
)

# Upgrade and abort-upgrade must leave the active diversions in place.
case "$1" in
	remove|abort-install)
		for path in "${paths[@]}"; do
			if [[ "$(dpkg-divert --listpackage "$path")" == openssh-local ]]; then
				dpkg-divert --package openssh-local --remove --rename --divert "$path.openssh-distribution" "$path"
			fi
		done
		;;
esac
SH
chmod 0755 "$PACKAGE_DIR/DEBIAN/preinst" "$PACKAGE_DIR/DEBIAN/postrm"

##
# Package dependencies and metadata
##

# dpkg-shlibdeps derives versioned dependencies from the actual ELF payload.
install -d -m 0755 "$WORKDIR/metadata/debian"
cat > "$WORKDIR/metadata/debian/control" <<EOF
Source: $PACKAGE
Section: net
Priority: optional
Maintainer: Local Administrator <root@localhost>

Package: $PACKAGE
Architecture: amd64
Description: Locally built OpenSSH client and server
EOF

elf_arguments=()

for binary in "${BINARIES[@]}"; do
	elf_arguments+=("-e$PACKAGE_DIR$binary")
done

dependencies=$(
	cd "$WORKDIR/metadata"
	dpkg-shlibdeps -O "${elf_arguments[@]}"
)

if [[ "$dependencies" != shlibs:Depends=* || "$dependencies" == *$'\n'* ]]; then
	die "Unexpected shared-library dependency output."
fi

dependencies=${dependencies#shlibs:Depends=}

if [[ -z "$dependencies" ]]; then
	die "No shared-library dependencies were generated."
fi

cat > "$PACKAGE_DIR/DEBIAN/control" <<EOF
Package: $PACKAGE
Version: $DEB_VERSION
Section: net
Priority: optional
Architecture: amd64
Maintainer: Local Administrator <root@localhost>
Depends: openssh-client, openssh-server, openssh-sftp-server, $dependencies
Description: Locally built OpenSSH $OPENSSH_VERSION client and server
 Authenticated upstream build with PAM and seccomp privilege separation.
 Reversible executable diversions preserve distribution configuration.
EOF

##
# Package assembly and checksums
##

(
	cd "$PACKAGE_DIR"
	find usr -type f -print0 | sort -z | xargs -0 md5sum > DEBIAN/md5sums
	find usr -type f -print0 | sort -z | xargs -0 sha256sum > "$WORKDIR/payload.sha256"
)

# install -D creates intermediate directories under the restrictive umask.
find "$PACKAGE_DIR" -type d -exec chmod 0755 {} +
chmod 0644 "$PACKAGE_DIR/DEBIAN/control" "$PACKAGE_DIR/DEBIAN/md5sums"
dpkg-deb --root-owner-group --build "$PACKAGE_DIR" "$DEB_FILE"
sha256sum "$DEB_FILE" > "$WORKDIR/package.sha256"

##
# Package installation
##

print_log "Installing $PACKAGE $DEB_VERSION."

sha256sum --check --strict "$WORKDIR/package.sha256"
INSTALL_STARTED=1
dpkg --install "$DEB_FILE"

##
# Installed payload verification
##

installed_metadata=$(dpkg-query --show --showformat='${Status} ${Version} ${Architecture}' "$PACKAGE")
if [[ "$installed_metadata" != "install ok installed $DEB_VERSION amd64" ]]; then
	die "Installed package metadata does not match."
fi

verification=$(dpkg --verify "$PACKAGE")
if [[ -n "$verification" ]]; then
	die "Package integrity verification failed: $verification"
fi

(
	cd /
	sha256sum --check --strict "$WORKDIR/payload.sha256"
)

for binary in "${BINARIES[@]}"; do
	if [[ "$(dpkg-divert --listpackage "$binary")" != "$PACKAGE" ]]; then
		die "Missing diversion for $binary."
	fi

	if [[ "$(dpkg-divert --truename "$binary")" != "$binary.openssh-distribution" ]]; then
		die "Wrong diversion target for $binary."
	fi

	if ! dpkg-query --listfiles "$PACKAGE" | grep -Fx "$binary" > /dev/null; then
		die "The package does not own $binary."
	fi

	mode=755

	if [[ "$binary" == /usr/lib/openssh/ssh-keysign ]]; then
		mode=4711
	fi

	if [[ -L "$binary" || "$(stat -c '%u:%g:%a' "$binary")" != "0:0:$mode" ]]; then
		die "Unexpected ownership or permissions on $binary."
	fi

	verify_elf "$binary"
done

verify_versions ""
/usr/sbin/sshd -t

##
# Service activation
##

print_log "Configuration and installed payload verified; restarting ssh.service."

systemctl restart ssh.service

if ! verify_daemon; then
	die "ssh.service is not running the newly installed daemon."
fi

##
# Save the verified rollback package
##

# Cache only a fully verified, activated package for the next run's rollback.
install -m 0600 "$DEB_FILE" "$STATE_DIR/current.deb.new"
cached_digest=$(sha256sum "$STATE_DIR/current.deb.new")
printf '%s  current.deb\n' "${cached_digest%% *}" > "$STATE_DIR/current.sha256.new"
mv -f "$STATE_DIR/current.deb.new" "$STATE_DIR/current.deb"
mv -f "$STATE_DIR/current.sha256.new" "$STATE_DIR/current.sha256"
INSTALL_STARTED=0

print_log "OpenSSH $OPENSSH_VERSION client, server and helpers installed and verified."
print_log "Confirm a new SSH login before closing this session. Re-run this script for future pinned upstream updates."
