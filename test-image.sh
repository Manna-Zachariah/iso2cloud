#!/usr/bin/env bash
# iso2cloud - local test of the built image, before sending it to AWS/Azure
#
# Boots a throwaway COPY of the image (the original stays untouched) the way
# a cloud would: fresh UEFI settings, cloud-init handing over an SSH key.
# Then checks that it boots, SSH works, cloud-init ran and the test page loads.
set -uo pipefail
export PATH="$HOME/iso2cloud/bin:$PATH"

B="$HOME/iso2cloud/build"
DISK="$B/iso2cloud.qcow2"
OVMF_CODE=/usr/share/OVMF/OVMF_CODE_4M.fd
OVMF_VARS=/usr/share/OVMF/OVMF_VARS_4M.fd
KEY="$HOME/.ssh/iso2cloud_test"
SSHO=(-q -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -i "$KEY" -p 2222)

[ -f "$DISK" ] || { echo "Image not found: $DISK (run build-image.sh first)"; exit 1; }
cd "$B"

echo "==> Preparing a throwaway test copy"
[ -f "$KEY" ] || ssh-keygen -q -t ed25519 -N '' -f "$KEY" -C iso2cloud-test
rm -f test.qcow2 test-seed.iso test-console.log
qemu-img create -q -f qcow2 -b "$DISK" -F qcow2 test.qcow2
cp "$OVMF_VARS" test_VARS.fd
printf '#cloud-config\nssh_authorized_keys:\n  - %s\n' "$(cat "$KEY.pub")" > test-user-data
printf 'instance-id: iso2cloud-test-%s\nlocal-hostname: iso2cloud-test\n' "$(date +%s)" > test-meta-data
cloud-localds test-seed.iso test-user-data test-meta-data

echo "==> Booting the test copy in the background"
qemu-system-x86_64 \
  -name iso2cloud-test \
  -machine q35,accel=kvm -cpu host -smp 2 -m 2048 \
  -drive if=pflash,format=raw,readonly=on,file="$OVMF_CODE" \
  -drive if=pflash,format=raw,file="$B/test_VARS.fd" \
  -drive file="$B/test.qcow2",if=virtio,format=qcow2 \
  -drive file="$B/test-seed.iso",format=raw,if=virtio,readonly=on \
  -nic user,model=virtio-net-pci,hostfwd=tcp:127.0.0.1:2222-:22,hostfwd=tcp:127.0.0.1:8081-:80 \
  -display none -serial file:"$B/test-console.log" \
  -daemonize -pidfile "$B/test.pid"

echo -n "==> Waiting for SSH (up to 5 minutes) "
UP=0
for i in $(seq 1 60); do
  if ssh "${SSHO[@]}" ubuntu@127.0.0.1 true 2>/dev/null; then UP=1; break; fi
  echo -n "."; sleep 5
done
echo

PASS=0; FAIL=0
check() {  # check "<description>" <command...>
  if "${@:2}" > /dev/null 2>&1; then echo "  PASS  $1"; PASS=$((PASS+1)); else echo "  FAIL  $1"; FAIL=$((FAIL+1)); fi
}
guest() { ssh "${SSHO[@]}" ubuntu@127.0.0.1 "$@"; }

echo "==> Checks"
check "Boots with fresh UEFI settings (like a cloud)" test "$UP" -eq 1
if [ "$UP" -eq 1 ]; then
  guest 'cloud-init status --wait' > /dev/null 2>&1
  check "SSH login with a key handed over by cloud-init" guest true
  check "cloud-init finished without errors"   guest 'cloud-init status | grep -q "status: done"'
  check "Fresh SSH host keys were generated"   guest 'ls /etc/ssh/ssh_host_ed25519_key.pub'
  check "New machine-id was generated"         guest 'test -s /etc/machine-id'
  check "Password login is disabled"           guest 'sudo passwd -S ubuntu | grep -q " L "'
  check "No installer network settings left (they break cloud networking)" guest '! ls /etc/cloud/cloud.cfg.d/ | grep -q installer'
  check "Network set up by cloud-init (not the installer)" guest 'ls /etc/netplan/50-cloud-init.yaml'
  check "Serial console is enabled"            guest 'grep -q console=ttyS0 /proc/cmdline'
  check "Nginx is running"                     guest 'systemctl is-active --quiet nginx'
  for i in $(seq 1 12); do curl -s http://127.0.0.1:8081/ | grep -q "Booted from my custom image" && break; sleep 5; done
  check "Test page loads"                      bash -c 'curl -s http://127.0.0.1:8081/ | grep -q "Booted from my custom image"'
  check "Ubuntu 24.04 is installed"            guest 'grep -q "24.04" /etc/os-release'
  if ! curl -s http://127.0.0.1:8081/ | grep -q "Booted from my custom image"; then
    echo
    echo "==> Test page details (for fixing):"
    guest 'systemctl status iso2cloud-page.service --no-pager 2>&1 | head -n 12; ls -l /usr/local/sbin/iso2cloud-page.sh /var/www/html/ 2>&1' || true
  fi
  echo
  echo "Test page says this cloud is: $(guest 'cloud-init query v1.cloud_name' 2>/dev/null)  (nocloud = local test)"
else
  echo "  The test copy did not come up. Last lines of its console:"
  tail -n 30 "$B/test-console.log"
fi

echo "==> Shutting down and deleting the test copy"
[ -f "$B/test.pid" ] && kill "$(cat "$B/test.pid")" 2>/dev/null
sleep 2
rm -f "$B/test.qcow2" "$B/test_VARS.fd" "$B/test.pid"

echo
echo "Result: $PASS passed, $FAIL failed"
if [ "$FAIL" -eq 0 ]; then
  st result "Local test" "$PASS/$PASS checks passed (QEMU/KVM, fresh UEFI, cloud-init NoCloud)"
  echo "Image is ready for conversion and upload."
else
  st result "Local test" "$PASS passed, $FAIL failed"
  echo "Send the FAIL lines (and test-console.log if it did not boot) to fix before uploading."
  exit 1
fi
