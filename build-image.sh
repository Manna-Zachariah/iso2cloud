#!/usr/bin/env bash
# iso2cloud - Phases 3 + 4: ISO -> installed, cloud-ready disk image
#
# What it does:
#   1. Pulls the installer kernel out of the Ubuntu ISO
#   2. Writes an Autoinstall answer file (so Ubuntu installs itself, no screen needed)
#   3. Boots the ISO in QEMU/KVM (UEFI) and installs Ubuntu onto an empty 8 GiB disk
#   4. During the install, makes the disk cloud-ready:
#        - cloud-init enabled for AWS (Ec2) and Azure
#        - serial console on (cloud boot logs)
#        - Nginx test page that reports which cloud it booted on
#        - generalized: no SSH host keys, no machine-id, locked password
# Output: ~/iso2cloud/build/iso2cloud.qcow2
#
# Takes about 15-25 minutes. Run it inside tmux.
set -euo pipefail
export PATH="$HOME/iso2cloud/bin:$PATH"

ISO="$HOME/iso2cloud/iso/ubuntu-24.04.5-live-server-amd64.iso"
B="$HOME/iso2cloud/build"
DISK="$B/iso2cloud.qcow2"
OVMF_CODE=/usr/share/OVMF/OVMF_CODE_4M.fd
OVMF_VARS=/usr/share/OVMF/OVMF_VARS_4M.fd

trap 'st stage install failed "Build stopped - see terminal output" || true' ERR

[ -f "$ISO" ] || { echo "ISO not found: $ISO"; exit 1; }
[ -f "$OVMF_CODE" ] || { echo "OVMF firmware not found. Files in /usr/share/OVMF:"; ls /usr/share/OVMF; exit 1; }
[ -w /dev/kvm ] || { echo "/dev/kvm not writable - is your user in the kvm group? (log out and back in)"; exit 1; }

mkdir -p "$B"
cd "$B"

echo "==> 1/5 Extracting installer kernel and initrd from the ISO"
sudo mkdir -p /mnt/iso2cloud-iso
mountpoint -q /mnt/iso2cloud-iso && sudo umount /mnt/iso2cloud-iso   # left over from an interrupted run
sudo mount -o loop,ro "$ISO" /mnt/iso2cloud-iso
rm -f "$B/vmlinuz" "$B/initrd"   # files copied from an ISO are read-only; remove old copies first
cp /mnt/iso2cloud-iso/casper/vmlinuz /mnt/iso2cloud-iso/casper/initrd "$B/"
chmod u+w "$B/vmlinuz" "$B/initrd"
sudo umount /mnt/iso2cloud-iso

echo "==> 2/5 Writing the in-image finalize script (cloud-ready + generalize)"
cat > "$B/finalize.sh" << 'FIN_EOF'
#!/bin/bash
# Runs INSIDE the freshly installed system, at the end of the install.
set -eux

# --- cloud-init: let it run on AWS and Azure -------------------------------
# The installer leaves settings that stop cloud-init from configuring a new
# machine. Remove them and tell cloud-init which clouds to look for.
rm -f /etc/cloud/cloud.cfg.d/99-installer.cfg \
      /etc/cloud/cloud.cfg.d/subiquity-disable-cloudinit-networking.cfg \
      /etc/cloud/ds-identify.cfg \
      /etc/cloud/cloud-init.disabled \
      /etc/cloud/cloud.cfg.d/90-installer-network.cfg
# The installer saves its own network settings (naming the build VM's network
# card). On AWS/Azure the card has a different name, so remove them and let
# cloud-init configure whatever card the cloud provides.
rm -f /etc/cloud/cloud.cfg.d/*installer*
cat > /etc/cloud/cloud.cfg.d/90-iso2cloud.cfg << 'EOF'
# iso2cloud: data sources to try at first boot
datasource_list: [ Ec2, Azure, NoCloud, None ]
EOF
# Let cloud-init write the network config for whichever cloud it lands on
rm -f /etc/netplan/*.yaml

# --- Boot settings: serial console (AWS/Azure show it as boot logs) ---------
sed -i 's/^GRUB_CMDLINE_LINUX_DEFAULT=.*/GRUB_CMDLINE_LINUX_DEFAULT="console=tty1 console=ttyS0,115200n8 earlyprintk=ttyS0 rootdelay=300"/' /etc/default/grub
sed -i 's/^GRUB_TIMEOUT=.*/GRUB_TIMEOUT=1/' /etc/default/grub
update-grub

# --- Test page: proves which cloud the image booted on -----------------------
# (Kept outside /var/lib/cloud, because 'cloud-init clean' below empties that folder.)
date -u +"%Y-%m-%d %H:%M UTC" > /etc/iso2cloud-build
cat > /usr/local/sbin/iso2cloud-page.sh << 'PAGE_EOF'
#!/bin/bash
# Wait until cloud-init has finished setting up this machine, then write the page
cloud-init status --wait > /dev/null 2>&1 || true
CLOUD=$(cloud-init query v1.cloud_name 2>/dev/null || echo unknown)
REGION=$(cloud-init query v1.region 2>/dev/null || echo unknown)
IID=$(cloud-init query v1.instance_id 2>/dev/null || echo unknown)
OS=$(. /etc/os-release; echo "$PRETTY_NAME")
cat > /var/www/html/index.html << EOP
<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>iso2cloud test page</title>
<style>body{font-family:-apple-system,"Segoe UI",Roboto,sans-serif;max-width:680px;margin:60px auto;padding:0 20px;color:#16202a;line-height:1.55}
h1{color:#15803d}table{border-collapse:collapse}td{padding:6px 16px 6px 0;border-top:1px solid #e3e7ec}td:first-child{color:#5b6672}</style></head>
<body>
<h1>&#9989; Booted from my custom image</h1>
<p>This server was started from an image built by <b>iso2cloud</b>: a stock Ubuntu 24.04 ISO, installed and prepared on the NEU Pextra private cloud, then imported into this cloud.</p>
<table>
<tr><td>Cloud</td><td><b>$CLOUD</b></td></tr>
<tr><td>Region</td><td>$REGION</td></tr>
<tr><td>Instance</td><td>$IID</td></tr>
<tr><td>Hostname</td><td>$(hostname)</td></tr>
<tr><td>OS</td><td>$OS</td></tr>
<tr><td>Kernel</td><td>$(uname -r)</td></tr>
<tr><td>Image built</td><td>$(cat /etc/iso2cloud-build 2>/dev/null)</td></tr>
<tr><td>Booted</td><td>$(date -u)</td></tr>
</table>
</body></html>
EOP
PAGE_EOF
chmod +x /usr/local/sbin/iso2cloud-page.sh
# Run it at every boot (the script itself waits for cloud-init)
cat > /etc/systemd/system/iso2cloud-page.service << 'EOF'
[Unit]
Description=iso2cloud test page (shows which cloud this image booted on)
# No ordering on cloud-init here: cloud-final waits for boot to finish, so
# ordering this unit after it creates a cycle. The script waits instead.
After=nginx.service
Wants=nginx.service

[Service]
Type=simple
ExecStart=/usr/local/sbin/iso2cloud-page.sh

[Install]
WantedBy=multi-user.target
EOF
systemctl enable nginx ssh iso2cloud-page.service

# --- Generalize: every machine made from this image starts fresh -------------
passwd -l ubuntu || true          # no password logins; SSH keys only (cloud-init adds yours)
rm -f /etc/ssh/ssh_host_*         # cloud-init creates new host keys on first boot
cloud-init clean --logs || true   # forget any previous cloud-init run
truncate -s 0 /etc/machine-id     # new machine ID on first boot
rm -f /var/lib/dbus/machine-id && ln -s /etc/machine-id /var/lib/dbus/machine-id
apt-get clean
rm -rf /tmp/* /var/tmp/*
FIN_EOF

echo "==> 3/5 Writing the Autoinstall answer file and seed disk"
FIN_B64=$(base64 -w0 "$B/finalize.sh")
PWHASH=$(openssl passwd -6 "$(head -c 24 /dev/urandom | base64)")   # random; the password is locked anyway
cat > "$B/user-data" << EOF
#cloud-config
autoinstall:
  version: 1
  locale: en_US.UTF-8
  keyboard:
    layout: us
  timezone: UTC
  storage:
    layout:
      name: direct
  identity:
    hostname: iso2cloud
    username: ubuntu
    password: "$PWHASH"
  ssh:
    install-server: true
    allow-pw: false
  packages:
    - cloud-init
    - cloud-guest-utils
    - nginx
  updates: security
  shutdown: poweroff
  late-commands:
    - 'echo $FIN_B64 | base64 -d > /target/root/iso2cloud-finalize.sh'
    - 'curtin in-target --target=/target -- bash /root/iso2cloud-finalize.sh'
    - 'rm -f /target/root/iso2cloud-finalize.sh'
EOF
printf 'instance-id: iso2cloud-install\nlocal-hostname: iso2cloud\n' > "$B/meta-data"
cloud-localds "$B/seed.iso" "$B/user-data" "$B/meta-data"

echo "==> 4/5 Creating an empty 8 GiB virtual disk"
rm -f "$DISK"
qemu-img create -f qcow2 "$DISK" 8G
cp "$OVMF_VARS" "$B/OVMF_VARS.fd"

echo "==> 5/5 Installing Ubuntu into the disk (QEMU/KVM, UEFI). About 15-25 minutes."
echo "    You will see installer messages. When it finishes, QEMU closes by itself."
echo "    (Emergency exit: Ctrl+A, then X)"
st stage install running "Autoinstall in progress - QEMU/KVM, UEFI, 8 GiB disk"
sleep 3
qemu-system-x86_64 \
  -name iso2cloud-build \
  -machine q35,accel=kvm -cpu host -smp 2 -m 4096 \
  -drive if=pflash,format=raw,readonly=on,file="$OVMF_CODE" \
  -drive if=pflash,format=raw,file="$B/OVMF_VARS.fd" \
  -drive file="$DISK",if=virtio,format=qcow2 \
  -drive file="$ISO",media=cdrom,readonly=on \
  -drive file="$B/seed.iso",format=raw,if=virtio,readonly=on \
  -kernel "$B/vmlinuz" -initrd "$B/initrd" \
  -append "autoinstall console=ttyS0,115200n8 ---" \
  -nic user,model=virtio-net-pci \
  -nographic -no-reboot

echo
echo "==> Install finished. Disk image:"
qemu-img info "$DISK"
USED=$(qemu-img info --output=json "$DISK" | jq -r '."actual-size"' | numfmt --to=iec)
st result "Disk image" "iso2cloud.qcow2 · 8 GiB virtual · $USED used · UEFI"
st stage install done "Ubuntu 24.04.5 installed unattended (Autoinstall) on QEMU/KVM, UEFI"
st stage prepare done "cloud-init (Ec2, Azure), serial console, Nginx test page, generalized"
sed -i 's/cloud-init + Azure Linux Agent/cloud-init (Azure datasource)/' /var/www/iso2cloud/dashboard/index.html 2>/dev/null || true

echo
echo "Done. Next: bash ~/iso2cloud/test-image.sh  (boots a test copy and checks it)"
