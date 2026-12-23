#!/usr/bin/env bash
# Remove infisical-env. Run as root.
#
# Usage: ./uninstall.sh [--prefix DIR]
#
# Removes the scripts and the systemd unit. Keeps /etc/infisical-env and the
# sealed credential in /etc/credstore.encrypted: delete those by hand if you
# no longer need them. Running stacks are not touched.

set -Eeuo pipefail

prefix=''
while (($#)); do
  case "$1" in
    --prefix)
      (($# >= 2)) || { echo "Usage: ./uninstall.sh [--prefix DIR]" >&2; exit 2; }
      prefix="${2%/}"
      shift
      ;;
    *)
      echo "Usage: ./uninstall.sh [--prefix DIR]" >&2
      exit 2
      ;;
  esac
  shift
done

if [[ -z $prefix && $EUID -ne 0 ]]; then
  echo "uninstall.sh: run as root (or pass --prefix DIR)" >&2
  exit 1
fi

# Stop the instances from running at the next boot. Containers keep running.
rm -f "$prefix"/etc/systemd/system/multi-user.target.wants/infisical-env@*.service

rm -f "$prefix/usr/local/bin/infisical-env" "$prefix/usr/local/bin/infisical-env-seal"
rm -f "$prefix/etc/systemd/system/infisical-env@.service"
rm -rf "$prefix/etc/systemd/system/infisical-env@.service.d"

[[ -n $prefix ]] || systemctl daemon-reload

echo "infisical-env removed."
echo "Kept: /etc/infisical-env (configuration) and /etc/credstore.encrypted/infisical-client-secret.cred."
