set -e

IMAGE_SIZE="8G"
FILESYSTEM_UUID="ee8d3593-59b1-480e-a3b6-4fefb17ee7d8"

if [ $# -lt 2 ]; then
    echo "Usage: $0 <distro-variant> <kernel>"
    exit 1
fi

if [ "$(id -u)" -ne 0 ]; then
    echo "Run as root"
    exit 1
fi

DISTRO=$1
KERNEL=$2
USERNAME=$3
PASSWORD=$4

distro_type=$(echo "$DISTRO" | cut -d'-' -f1)
distro_variant=$(echo "$DISTRO" | cut -d'-' -f2)

if [ "$distro_type" != "debian" ]; then
    echo "Only debian supported"
    exit 1
fi

distro_version="trixie"

TIMESTAMP=$(date +"%Y%m%d_%H%M%S")

# 🔥 MULTI FLAVOUR
FLAVOURS=("gnome-shell-mobile")
BOOTMODES=("dual")

for FLAVOUR in "${FLAVOURS[@]}"; do
for MODE in "${BOOTMODES[@]}"; do

echo ""
echo "======================================"
echo "🚀 BUILD: $FLAVOUR - $MODE"
echo "======================================"

ROOTFS_IMG="${distro_type}_${distro_version}_${FLAVOUR}_${MODE}_${TIMESTAMP}.img"

rm -rf rootdir || true

truncate -s $IMAGE_SIZE "$ROOTFS_IMG"
mkfs.ext4 "$ROOTFS_IMG"

mkdir rootdir
mount -o loop "$ROOTFS_IMG" rootdir

# bootstrap
debootstrap --arch=arm64 "$distro_version" rootdir http://deb.debian.org/debian/

# mount
mount --bind /dev rootdir/dev
mount --bind /dev/pts rootdir/dev/pts
mount -t proc proc rootdir/proc
mount -t sysfs sys rootdir/sys

# base packages
chroot rootdir apt update
chroot rootdir apt install -y \
    systemd sudo vim wget curl \
    network-manager openssh-server \
    wpasupplicant dbus

echo "🧩 Building sheng Qualcomm SSC dependency packages..."

# Build native arm64 packages inside the Debian Trixie rootfs.
chroot rootdir bash -c '
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends \
  build-essential git patch meson ninja-build pkg-config \
  protobuf-compiler protobuf-c-compiler libprotobuf-c-dev libglib2.0-dev python3-dev \
  libqmi-glib-dev libmbim-glib-dev libqrtr-glib-dev

WORK=/tmp/sheng-dependency-build
rm -rf "$WORK"
mkdir -p "$WORK"

clone_with_retry() {
  local url="$1"
  local destination="$2"
  local attempt
  for attempt in 1 2 3 4 5; do
    rm -rf "$destination"
    echo "Fetching $url (attempt $attempt/5)"
    if GIT_TERMINAL_PROMPT=0 git -c http.version=HTTP/1.1 \
      -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=60 \
      clone --depth 1 "$url" "$destination"; then
      return 0
    fi
    if [ "$attempt" -lt 5 ]; then
      sleep $((attempt * 8))
    fi
  done
  echo "ERROR: unable to fetch $url after 5 attempts"
  return 1
}

clone_with_retry https://codeberg.org/DylanVanAssche/libssc.git "$WORK/libssc"
cd "$WORK/libssc"

curl -fsSL https://raw.githubusercontent.com/code002-2/archlinux-sheng/main/patches/wait_for_qmi_service.patch -o "$WORK/wait_for_qmi_service.patch"
patch -Np1 < "$WORK/wait_for_qmi_service.patch" || true
if ! grep -qE "for[[:space:]]*\\([^)]*(attempt|tries|retry)|retry|RETRY" src/libssc-client.c; then
  echo "ERROR: required QRTR readiness retry logic is missing"
  exit 1
fi

LIBSSC_VERSION="$(grep -m1 "^[[:space:]]*version:" meson.build | grep -oE "[0-9]+(\\.[0-9]+)+" | head -n1)"
test -n "$LIBSSC_VERSION"
meson setup build --prefix=/usr
meson compile -C build

PKG="$WORK/libssc-package"
mkdir -p "$PKG/DEBIAN"
DESTDIR="$PKG" meson install -C build
cat > "$PKG/DEBIAN/control" <<EOF
Package: libssc
Version: ${LIBSSC_VERSION}-1
Section: libs
Priority: optional
Architecture: arm64
Depends: libc6, libglib2.0-0t64, libprotobuf-c1, libqmi-glib5, libmbim-glib4, libqrtr-glib0
Maintainer: sheng-rootfs-builder
Description: Qualcomm Sensor Core client library for Xiaomi Pad 6S Pro
EOF
dpkg-deb --build "$PKG" "/tmp/libssc_${LIBSSC_VERSION}-1_arm64.deb"

clone_with_retry https://github.com/ianchb/debian-sheng.git "$WORK/debian-sheng"
SENSOR_PKG="$WORK/sheng-sensors-package"
mkdir -p "$SENSOR_PKG/DEBIAN"
cp -a "$WORK/debian-sheng/sheng-sensors-files/usr" "$SENSOR_PKG/"
cat > "$SENSOR_PKG/DEBIAN/control" <<EOF
Package: sheng-sensors
Version: 20240917-1
Section: admin
Priority: optional
Architecture: arm64
Depends: systemd
Maintainer: sheng-rootfs-builder
Description: Qualcomm SSC sensor registry and configuration for Xiaomi Pad 6S Pro
EOF
dpkg-deb --build "$SENSOR_PKG" /tmp/sheng-sensors_20240917-1_arm64.deb
mkdir -p /tmp/device-deps
mv /tmp/libssc_*-1_arm64.deb /tmp/sheng-sensors_20240917-1_arm64.deb /tmp/device-deps/
dpkg-deb --info /tmp/device-deps/libssc_*-1_arm64.deb
dpkg-deb --info /tmp/device-deps/sheng-sensors_20240917-1_arm64.deb
# Remove compiler/toolchain and development headers from the final image.
# Runtime libraries are installed later as dependencies of the local libssc package.
apt-get purge -y build-essential git patch meson ninja-build pkg-config \
  protobuf-compiler libprotobuf-c-dev libglib2.0-dev \
  libqmi-glib-dev libmbim-glib-dev libqrtr-glib-dev
apt-get autoremove -y
apt-get clean
'

echo "📦 Installing device-specific .deb packages..."

# Copy semua .deb ke rootfs
wget https://github.com/ianchb/xiaomi-mipps-auth/releases/download/0.21/xiaomi-mipps-auth_0.21_arm64.deb
wget https://github.com/ianchb/xiaomi-sheng-thp/releases/download/v0.3.9/xiaomi-sheng-thp_0.3.9_arm64.deb
wget https://github.com/ianchb/xiaomi-sheng-fingerprint/releases/download/v0.1.4/xiaomi-sheng-fingerprint_0.1.4_arm64.deb
wget https://github.com/ianchb/xiaomi-sheng-keyboard-helper/releases/download/v0.2.0/xiaomi-sheng-keyboard-helper_0.2.0_arm64.deb
cp *.deb rootdir/tmp/

# Place locally-built dependency packages alongside the upstream driver packages.
cp rootdir/tmp/device-deps/*.deb rootdir/tmp/
ls -lah rootdir/tmp/

# Install all local packages with strict dependency resolution.
chroot rootdir bash -c 'apt-get update && apt-get install -y --allow-downgrades -o Dpkg::Options::="--force-overwrite" /tmp/*.deb' || exit 1

echo "✅ All custom .deb installed"

# root password
chroot rootdir bash -c "echo -e '1234\n1234' | passwd root"

echo "xiaomi-$FLAVOUR-$MODE" > rootdir/etc/hostname

# =========================
# 🖥️ DESKTOP
# =========================
if [ "$distro_variant" = "desktop" ]; then

    if [ "$FLAVOUR" = "plasma-mobile" ]; then
        chroot rootdir apt install -y \
            plasma-mobile konsole sddm firefox-esr

        chroot rootdir systemctl disable gdm3 2>/dev/null || true
        chroot rootdir systemctl enable sddm

    elif [ "$FLAVOUR" = "gnome-shell-mobile" ]; then
    
        cat > rootdir/etc/apt/sources.list.d/debian.sources <<EOF
Types: deb deb-src
URIs: http://deb.debian.org/debian
Suites: trixie trixie-updates
Components: main
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg

Types: deb deb-src
URIs: http://security.debian.org/debian-security
Suites: trixie-security
Components: main
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
EOF

    : > rootdir/etc/apt/sources.list

        chroot rootdir apt update

        chroot rootdir apt-get build-dep -y gnome-shell mutter gnome-settings-daemon
        chroot rootdir apt install -y \
            gnome-shell gnome-session gnome-terminal gdm3 firefox-esr gnome-console

        wget https://github.com/alghiffaryfa19/gnome-shell-mobile-builder/releases/download/gnome-shell-48/gnome-shell-mobile.deb
        wget https://github.com/alghiffaryfa19/gnome-shell-mobile-builder/releases/download/mutter-48/mutter-mobile.deb
        wget https://github.com/alghiffaryfa19/gnome-shell-mobile-builder/releases/download/gsd-48/gsd-mobile.deb

        

        cp ./*.deb rootdir/tmp/
        chroot rootdir bash -c 'apt-get install -y --allow-downgrades -o Dpkg::Options::="--force-overwrite" /tmp/*.deb'
        
        chroot rootdir apt-mark hold gnome-shell mutter gnome-settings-daemon

        chroot rootdir systemctl enable gdm3

        git clone https://github.com/phildevprog/force-phone-mode.git rootdir/.local/share/gnome-shell/extensions/force-phone-mode@phildevprog.com
        chroot rootdir gnome-extensions enable force-phone-mode@phildevprog.com
        
    fi

    # user
    chroot rootdir useradd -m -s /bin/bash $USERNAME
    echo "$USERNAME:$PASSWORD" | chroot rootdir chpasswd
    chroot rootdir usermod -aG sudo $USERNAME

    # autologin
    if [ "$FLAVOUR" = "lomiri" ]; then
        mkdir -p rootdir/etc/lightdm/lightdm.conf.d
        cat > rootdir/etc/lightdm/lightdm.conf.d/50-autologin.conf <<EOF
[Seat:*]
autologin-user=$USERNAME
autologin-user-timeout=0
user-session=lomiri
greeter-session=lightdm-gtk-greeter
EOF

    else
        mkdir -p rootdir/etc/gdm3
        cat > rootdir/etc/gdm3/daemon.conf <<EOF
[daemon]
AutomaticLoginEnable=true
AutomaticLogin=$USERNAME
EOF
    fi

    chroot rootdir systemctl enable NetworkManager
    chroot rootdir systemctl set-default graphical.target
fi

# =========================
# 💽 FSTAB (INI KUNCI)
# =========================

if [ "$MODE" = "dual" ]; then
    echo "PARTLABEL=linux / ext4 defaults,x-systemd.growfs 0 1" > rootdir/etc/fstab
else
    echo "PARTLABEL=userdata / ext4 defaults,x-systemd.growfs 0 1" > rootdir/etc/fstab
fi

# clean
chroot rootdir apt clean

# unmount
umount rootdir/dev/pts || true
umount rootdir/dev || true
umount rootdir/proc || true
umount rootdir/sys || true
umount rootdir || true

rm -rf rootdir

# uuid
tune2fs -U $FILESYSTEM_UUID "$ROOTFS_IMG"

echo "✅ DONE: $ROOTFS_IMG"

# compress
echo "🗜️ compressing..."
7z a "${ROOTFS_IMG}.7z" "$ROOTFS_IMG"

done
done
