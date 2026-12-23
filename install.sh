#!/usr/bin/env bash
# Install infisical-env. Run as root from a checkout of this repository.
#
# Usage: ./install.sh [--tpm | --no-tpm] [--prefix DIR]
#
#   --tpm      install the drop-in that loads the TPM-sealed client secret
#   --no-tpm   do not install it; the secret comes from CLIENT_SECRET_FILE
#   (neither)  detect: --tpm if this machine has a usable TPM 2.0
#   --prefix   install under DIR instead of / (packaging and tests)
#
# Safe to run again: existing configuration is never overwritten.

set -Eeuo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
prefix=''
tpm='auto'

usage() {
  sed -n '2,11s/^# \{0,1\}//p' "${BASH_SOURCE[0]}" >&2
  exit 2
}

while (($#)); do
  case "$1" in
    --tpm) tpm='yes' ;;
    --no-tpm) tpm='no' ;;
    --prefix)
      (($# >= 2)) || usage
      prefix="${2%/}"
      shift
      ;;
    *) usage ;;
  esac
  shift
done

if [[ -z $prefix && $EUID -ne 0 ]]; then
  echo "install.sh: run as root (or pass --prefix DIR)" >&2
  exit 1
fi

# Ask systemd whether a TPM 2.0 can be used for credentials. A full "yes" also
# requires firmware (UEFI) support, which a BIOS-booted VM with a virtual TPM
# lacks while still being perfectly able to seal and unseal. What sealing needs
# is the kernel driver, the tpm subsystem and the TPM libraries.
has_tpm2() {
  local report
  report="$(systemd-creds has-tpm2 2>/dev/null || true)"
  [[ -n $report ]] || report="$(systemd-analyze has-tpm2 2>/dev/null || true)"
  [[ $report == yes* ]] && return 0
  grep -qxF -- '+driver' <<<"$report" &&
    grep -qxF -- '+subsystem' <<<"$report" &&
    grep -qxF -- '+libraries' <<<"$report"
}

if [[ $tpm == auto ]]; then
  if has_tpm2; then
    tpm='yes'
    echo "TPM 2.0 detected: installing in TPM mode (override with --no-tpm)."
  else
    tpm='no'
    echo "No usable TPM 2.0 detected: installing in no-TPM mode (override with --tpm)."
  fi
fi

bin_dir="$prefix/usr/local/bin"
unit_dir="$prefix/etc/systemd/system"
dropin_dir="$unit_dir/infisical-env@.service.d"
conf_dir="$prefix/etc/infisical-env"

install -d -m 755 "$bin_dir" "$unit_dir"
install -m 755 "$SRC/bin/infisical-env" "$SRC/bin/infisical-env-seal" "$bin_dir/"
install -m 644 "$SRC/systemd/infisical-env@.service" "$unit_dir/"

if [[ $tpm == yes ]]; then
  install -d -m 755 "$dropin_dir"
  install -m 644 "$SRC/systemd/infisical-env@.service.d/credential.conf" "$dropin_dir/"
else
  rm -f "$dropin_dir/credential.conf"
  rmdir "$dropin_dir" 2>/dev/null || true
fi

install -d -m 700 "$conf_dir"
if [[ ! -e $conf_dir/infisical-env.conf ]]; then
  install -m 600 "$SRC/examples/infisical-env.conf" "$conf_dir/infisical-env.conf"
  conf_note="created $conf_dir/infisical-env.conf, edit it"
else
  conf_note="kept your existing $conf_dir/infisical-env.conf"
fi

[[ -n $prefix ]] || systemctl daemon-reload

echo "infisical-env installed ($conf_note)."
echo
echo "Next steps:"
echo "  1. Edit /etc/infisical-env/infisical-env.conf (API URL, client ID, project ID)."
if [[ $tpm == yes ]]; then
  echo "  2. Seal the client secret with the TPM:  infisical-env-seal"
else
  echo "  2. No TPM mode: put the client secret in a root-only file (chmod 600)"
  echo "     and set CLIENT_SECRET_FILE in infisical-env.conf."
fi
echo "  3. Create /etc/infisical-env/<stack>.conf (see examples/myapp.conf)."
echo "  4. systemctl enable --now infisical-env@<stack>.service"
