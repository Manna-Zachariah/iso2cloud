#!/usr/bin/env bash
# iso2cloud - Phase 5: convert the built image into each cloud's disk format
#   AWS   -> RAW (plain disk bytes; uploaded block by block into an EBS snapshot)
#   Azure -> fixed-size VHD (Azure only accepts fixed VHDs whose size is a whole number of MiB)
set -euo pipefail
export PATH="$HOME/iso2cloud/bin:$PATH"
B="$HOME/iso2cloud/build"
cd "$B"
[ -f iso2cloud.qcow2 ] || { echo "iso2cloud.qcow2 not found - run build-image.sh first"; exit 1; }
trap 'st stage convert failed "Conversion stopped - see terminal output" || true' ERR

st stage convert running "qcow2 -> RAW (AWS) and fixed VHD (Azure)"

echo "==> 1/2 qcow2 -> RAW (for AWS)"
rm -f iso2cloud.raw
qemu-img convert -p -O raw iso2cloud.qcow2 iso2cloud.raw

echo "==> 2/2 RAW -> fixed VHD (for Azure)"
rm -f iso2cloud.vhd
qemu-img convert -p -O vpc -o subformat=fixed,force_size=on iso2cloud.raw iso2cloud.vhd

echo "==> Checking sizes (reading the VHD footer, which is what Azure checks)"
RAW_BYTES=$(stat -c %s iso2cloud.raw)
VHD_FILE=$(stat -c %s iso2cloud.vhd)
FOOTER=$(tail -c 512 iso2cloud.vhd | head -c 8)                                          # "conectix" = VHD footer
VHD_DISK=$(tail -c 512 iso2cloud.vhd | dd bs=1 skip=48 count=8 2>/dev/null | od -An -tu8 --endian=big | tr -d ' ')  # disk size
VHD_TYPE=$(tail -c 512 iso2cloud.vhd | dd bs=1 skip=60 count=4 2>/dev/null | od -An -tu4 --endian=big | tr -d ' ')  # 2 = fixed
echo "   RAW size:            $RAW_BYTES bytes"
echo "   VHD disk size:       $VHD_DISK bytes  (must be a multiple of 1 MiB = 1048576)"
echo "   VHD file size:       $VHD_FILE bytes  (disk size + 512-byte footer)"
echo "   VHD footer / type:   $FOOTER / $VHD_TYPE  (want conectix / 2 = fixed)"
[ "$FOOTER" = "conectix" ] || { echo "Not a valid VHD footer - Azure would reject it"; exit 1; }
[ "$VHD_TYPE" -eq 2 ] || { echo "VHD is not fixed-size - Azure would reject it"; exit 1; }
[ $((VHD_DISK % 1048576)) -eq 0 ] || { echo "VHD size is not MiB-aligned - Azure would reject it"; exit 1; }
[ "$VHD_FILE" -eq $((VHD_DISK + 512)) ] || { echo "VHD file size does not match its footer - Azure would reject it"; exit 1; }
[ "$VHD_DISK" -eq "$RAW_BYTES" ] || { echo "VHD and RAW sizes differ"; exit 1; }
echo "   All checks passed."

st result "AWS disk" "iso2cloud.raw · RAW · $(numfmt --to=iec "$RAW_BYTES")"
st result "Azure disk" "iso2cloud.vhd · fixed VHD · $(numfmt --to=iec "$VHD_DISK") + 512-byte footer"
st stage convert done "RAW for AWS, fixed 1 MiB-aligned VHD for Azure"
echo
echo "Done. Next: bash ~/iso2cloud/aws-deploy.sh"
