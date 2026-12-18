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
