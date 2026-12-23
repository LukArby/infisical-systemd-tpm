#!/usr/bin/env bash
# Test suite. Runs bin/infisical-env against stub binaries; needs no root,
# no network, no Infisical. Usage: tests/run.sh [test-name-filter]
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="$ROOT/bin/infisical-env"
STUBS="$ROOT/tests/stubs"
EXPECTED_ENV=$'DB_PASSWORD=\'s3cr3t value\'\nAPI_KEY=\'abc=123\''
SECRET='client-secret-xyz'
TOKEN='stub-access-token'

pass=0
fail=0
rc=0
T=''
RC=0
problems=()

setup() {
  T="$(mktemp -d)"
  CONF="$T/etc"
  OUT="$T/run"
  STACK_DIR="$T/stack"
  STUB_LOG="$T/stub.log"
  mkdir -p "$CONF" "$T/cred" "$STACK_DIR"
  : >"$STUB_LOG"
  cat >"$CONF/infisical-env.conf" <<CONF
INFISICAL_API_URL=https://infisical.example.com/api
CLIENT_ID=cid-123
PROJECT_ID=p1
OUT_DIR=$OUT
WAIT_SECONDS=1
CONF
  : >"$CONF/demo.conf"
  chmod 600 "$CONF"/*.conf
  printf '%s' "$SECRET" >"$T/cred/infisical-client-secret"
  USE_CRED=1
  RUN_PATH="$STUBS:/usr/bin:/bin"
  EXTRA_ENV=()
}

teardown() { [[ -n $T ]] && rm -rf "$T"; T=''; }

# run [args...] -> sets RC, writes $T/out and $T/err
run() {
  local envargs=(PATH="$RUN_PATH" HOME="$T" INFISICAL_ENV_CONFIG_DIR="$CONF" STUB_LOG="$STUB_LOG")
  [[ $USE_CRED == 1 ]] && envargs+=(CREDENTIALS_DIRECTORY="$T/cred")
  envargs+=("${EXTRA_ENV[@]}")
  env -i "${envargs[@]}" "$BIN" "$@" >"$T/out" 2>"$T/err"
  RC=$?
}

check() { # check "description" command...
  local desc="$1"
  shift
  "$@" >/dev/null 2>&1 || problems+=("$desc")
}
is_rc() { [[ $RC -eq $1 ]]; }
log_has() { grep -qF -- "$1" "$STUB_LOG"; }
log_lacks() { ! grep -qF -- "$1" "$STUB_LOG"; }
argv_lacks() { ! awk -v s="$1" '/ARGV:/ && index($0, s) { found = 1 } END { exit !found }' "$STUB_LOG"; }
no_env_file() { [[ ! -e $OUT/demo.env ]]; }
no_tmp() { [[ ! -d $OUT ]] || [[ -z "$(find "$OUT" -name '*tmp*' -print -quit)" ]]; }
file_is() { [[ "$(cat "$1")" == "$2" ]]; }
mode_is() { [[ "$(stat -c %a "$1")" == "$2" ]]; }
err_has() { grep -qF -- "$1" "$T/err"; }

# ---------------------------------------------------------------- Task 1

t_happy_path() {
  run demo
  check "exit 0 (got $RC: $(cat "$T/err"))" is_rc 0
  check "env file has the exported content" file_is "$OUT/demo.env" "$EXPECTED_ENV"
  check "env file mode 600" mode_is "$OUT/demo.env" 600
  check "output dir mode 700" mode_is "$OUT" 700
  check "logs in with universal auth" log_has 'login --method=universal-auth'
  check "exports dotenv for project, env, path" log_has \
    'export --format=dotenv --projectId=p1 --env=prod --path=/demo'
  check "targets the configured API" log_has '--domain=https://infisical.example.com/api'
  check "probes API status" log_has 'https://infisical.example.com/api/status'
}

t_secret_not_in_argv() {
  run demo
  check "client secret absent from argv" argv_lacks "$SECRET"
  check "token absent from argv" argv_lacks "$TOKEN"
  check "client secret passed by env" log_has "CLIENT_SECRET=$SECRET"
  check "token passed by env" log_has "TOKEN=$TOKEN"
  check "secret not in stdout" bash -c "! grep -qF '$SECRET' '$T/out'"
  check "secret not in stderr" bash -c "! grep -qF '$SECRET' '$T/err'"
  check "secret values not in stdout" bash -c "! grep -qF 's3cr3t' '$T/out'"
}

t_secret_from_file_fallback() {
  USE_CRED=0
  printf '%s\n' "$SECRET" >"$T/secret"
  chmod 600 "$T/secret"
  echo "CLIENT_SECRET_FILE=$T/secret" >>"$CONF/infisical-env.conf"
  run demo
  check "exit 0 (got $RC: $(cat "$T/err"))" is_rc 0
  check "secret read from file" log_has "CLIENT_SECRET=$SECRET"
}

t_secret_file_too_open() {
  USE_CRED=0
  printf '%s\n' "$SECRET" >"$T/secret"
  chmod 644 "$T/secret"
  echo "CLIENT_SECRET_FILE=$T/secret" >>"$CONF/infisical-env.conf"
  run demo
  check "exit 1" is_rc 1
  check "no env file" no_env_file
}

t_missing_secret_fails_closed() {
  USE_CRED=0
  run demo
  check "exit 1" is_rc 1
  check "no env file" no_env_file
  check "never called infisical" log_lacks 'infisical ARGV'
}

t_bad_stack_name() {
  local name
  for name in '../x' 'a/b' 'a b' '' '-x' 'UPPER'; do
    run "$name"
    check "rejects '$name' with exit 2 (got $RC)" is_rc 2
  done
  run
  check "no argument gives exit 2" is_rc 2
  run demo extra
  check "two stacks give exit 2" is_rc 2
  check "nothing written" bash -c "[[ ! -d '$OUT' ]]"
}

t_conf_world_writable() {
  chmod 666 "$CONF/demo.conf"
  run demo
  check "exit 1" is_rc 1
  check "no env file" no_env_file
  check "explains why" err_has 'writable'
}

t_conf_group_writable() {
  local mode
  for mode in 660 620 602; do
    chmod "$mode" "$CONF/demo.conf"
    run demo
    check "mode $mode: exit 1 (got $RC)" is_rc 1
    check "mode $mode: no env file" no_env_file
  done
}

t_global_conf_writable() {
  chmod 660 "$CONF/infisical-env.conf"
  run demo
  check "exit 1" is_rc 1
  check "names the global conf" err_has 'infisical-env.conf'
  check "never called infisical" log_lacks 'infisical ARGV'
}

t_conf_foreign_owner() {
  ((EUID == 0)) || return 0 # needs root to give the file away
  chown nobody "$CONF/demo.conf"
  run demo
  check "exit 1" is_rc 1
  check "explains why" err_has 'owned by'
}

t_login_empty_token() {
  EXTRA_ENV=(STUB_LOGIN=empty)
  run demo
  check "exit 1" is_rc 1
  check "export never attempted" log_lacks 'ARGV: export'
  check "no env file" no_env_file
}

t_bad_wait_seconds() {
  sed -i 's/^WAIT_SECONDS=.*/WAIT_SECONDS=soon/' "$CONF/infisical-env.conf"
  run demo
  check "exit 1" is_rc 1
  check "names the setting" err_has 'WAIT_SECONDS'
}

t_out_dir_symlink_refused() {
  mkdir "$T/elsewhere"
  ln -s "$T/elsewhere" "$OUT"
  run demo
  check "exit 1" is_rc 1
  check "explains why" err_has 'symlink'
  check "nothing written through the link" bash -c "[[ -z \"\$(ls -A '$T/elsewhere')\" ]]"
}

t_out_dir_foreign_owner_refused() {
  ((EUID == 0)) || return 0
  mkdir "$OUT"
  chown nobody "$OUT"
  run demo
  check "exit 1" is_rc 1
  check "no env file" no_env_file
}

t_out_dir_stays_root_only() {
  mkdir -m 755 "$OUT"
  run demo
  check "exit 0" is_rc 0
  check "existing loose directory tightened to 700" mode_is "$OUT" 700
}

t_conf_symlink_refused() {
  mv "$CONF/demo.conf" "$T/real.conf"
  ln -s "$T/real.conf" "$CONF/demo.conf"
  run demo
  check "exit 1" is_rc 1
  check "says it is a symlink" err_has 'symlink'
}

t_reserved_stack_name() {
  run infisical-env
  check "exit 2 (got $RC)" is_rc 2
  check "never called infisical" log_lacks 'infisical ARGV'
}

t_secret_file_foreign_owner() {
  ((EUID == 0)) || return 0 # needs root to give the file away
  USE_CRED=0
  printf '%s\n' "$SECRET" >"$T/secret"
  chmod 600 "$T/secret"
  chown nobody "$T/secret"
  echo "CLIENT_SECRET_FILE=$T/secret" >>"$CONF/infisical-env.conf"
  run demo
  check "exit 1" is_rc 1
  check "explains why" err_has 'owned by'
  check "never called infisical" log_lacks 'infisical ARGV'
}

t_stale_temp_files_swept() {
  mkdir -m 700 "$OUT"
  printf 'LEFTOVER=secret\n' >"$OUT/.demo.env.tmp.abc123"
  printf 'OTHER=1\n' >"$OUT/.other.env.tmp.zzz"
  run demo
  check "exit 0" is_rc 0
  check "this stack's stale temp file removed" test ! -e "$OUT/.demo.env.tmp.abc123"
  check "another stack's temp file left alone" test -e "$OUT/.other.env.tmp.zzz"
}

t_missing_stack_conf() {
  run other
  check "exit 1" is_rc 1
  check "names the missing file" err_has 'other.conf'
}

t_missing_required_setting() {
  sed -i '/^CLIENT_ID=/d' "$CONF/infisical-env.conf"
  run demo
  check "exit 1" is_rc 1
  check "names the setting" err_has 'CLIENT_ID'
}

t_export_empty_keeps_old() {
  local mode
  for mode in empty fail; do
    mkdir -p "$OUT"
    printf 'OLD=1\n' >"$OUT/demo.env"
    EXTRA_ENV=(STUB_EXPORT="$mode")
    run demo
    check "$mode: exit 1" is_rc 1
    check "$mode: old file untouched" file_is "$OUT/demo.env" 'OLD=1'
  done
}

t_login_fails() {
  EXTRA_ENV=(STUB_LOGIN=fail)
  run demo
  check "exit 1" is_rc 1
  check "no env file" no_env_file
  check "export never attempted" log_lacks 'ARGV: export'
}

t_no_tmp_left() {
  EXTRA_ENV=(STUB_EXPORT=fail)
  run demo
  check "no temp file after failure" no_tmp
  EXTRA_ENV=()
  run demo
  check "env file written on success" test -s "$OUT/demo.env"
  check "no temp file after success" no_tmp
}

t_api_never_ready() {
  local start=$SECONDS
  EXTRA_ENV=(STUB_CURL=fail)
  run demo
  check "exit 1" is_rc 1
  check "gives up within 5 s" bash -c "(( $SECONDS - $start <= 5 ))"
  check "never logged in" log_lacks 'ARGV: login'
  check "no env file" no_env_file
  check "says the API is unreachable" err_has 'not reachable'
}

t_cli_missing() {
  # A PATH that holds only what the script needs before it looks for the CLI,
  # so the test also works on machines where the real Infisical CLI is installed.
  local tool
  mkdir "$T/pathonly"
  ln -s "$STUBS/curl" "$STUBS/docker" "$T/pathonly/"
  for tool in bash stat cat grep mktemp install chmod mv rm sleep; do
    ln -s "$(command -v "$tool")" "$T/pathonly/$tool"
  done
  RUN_PATH="$T/pathonly"
  run demo
  check "exit 1" is_rc 1
  check "says the CLI is missing" err_has 'infisical CLI not found'
  check "no env file" no_env_file
}

t_stack_overrides() {
  printf 'PROJECT_ID=p2\nSECRET_PATH=/custom\nENVIRONMENT=staging\n' >"$CONF/demo.conf"
  run demo
  check "exit 0 (got $RC: $(cat "$T/err"))" is_rc 0
  check "uses stack project, env, path" log_has '--projectId=p2 --env=staging --path=/custom'
}

t_environment_cannot_inject_settings() {
  EXTRA_ENV=(PROJECT_ID=evil SECRET_PATH=/evil)
  run demo
  check "ignores settings from the caller's environment" log_has '--projectId=p1 --env=prod --path=/demo'
}

# ---------------------------------------------------------------- Task 2

t_compose_up() {
  echo "COMPOSE_DIR=$STACK_DIR" >"$CONF/demo.conf"
  run demo
  check "exit 0 (got $RC: $(cat "$T/err"))" is_rc 0
  check "runs compose up with force-recreate" log_has 'docker ARGV: compose up -d --force-recreate'
  check "runs it in the stack directory" log_has "docker CWD: $STACK_DIR"
}

t_no_up_flag() {
  echo "COMPOSE_DIR=$STACK_DIR" >"$CONF/demo.conf"
  run --no-up demo
  check "exit 0" is_rc 0
  check "env file rendered" test -s "$OUT/demo.env"
  check "docker not called" log_lacks 'docker ARGV'
}

t_no_compose_dir() {
  run demo
  check "exit 0" is_rc 0
  check "docker not called" log_lacks 'docker ARGV'
}

t_compose_dir_missing() {
  echo "COMPOSE_DIR=$T/nope" >"$CONF/demo.conf"
  run demo
  check "exit 1" is_rc 1
  check "env file still rendered" test -s "$OUT/demo.env"
  check "names the directory" err_has "$T/nope"
  check "docker not called" log_lacks 'docker ARGV'
}

t_render_fail_no_compose() {
  echo "COMPOSE_DIR=$STACK_DIR" >"$CONF/demo.conf"
  EXTRA_ENV=(STUB_EXPORT=fail)
  run demo
  check "exit 1" is_rc 1
  check "docker not called" log_lacks 'docker ARGV'
}

t_compose_fails() {
  echo "COMPOSE_DIR=$STACK_DIR" >"$CONF/demo.conf"
  EXTRA_ENV=(STUB_DOCKER=fail)
  run demo
  check "exit 1" is_rc 1
  check "env file kept" test -s "$OUT/demo.env"
}

# ---------------------------------------------------------------- Task 3

UNIT="$ROOT/systemd/infisical-env@.service"
DROPIN="$ROOT/systemd/infisical-env@.service.d/credential.conf"

unit_has() { grep -qxF -- "$1" "$UNIT"; }
installed_mode() { mode_is "$T/root/$1" "$2"; }

t_unit_directives() {
  local line
  for line in \
    'Type=oneshot' 'RemainAfterExit=yes' \
    'ExecStart=/usr/local/bin/infisical-env %i' \
    'Requires=docker.service' 'Wants=network-online.target' \
    'After=docker.service network-online.target' \
    'Restart=on-failure' 'RestartSec=15' 'RestartPreventExitStatus=2' \
    'StartLimitIntervalSec=10min' 'StartLimitBurst=5' \
    'WantedBy=multi-user.target'; do
    check "unit has: $line" unit_has "$line"
  done
  check "drop-in loads the sealed credential" grep -qxF \
    'LoadCredentialEncrypted=infisical-client-secret:/etc/credstore.encrypted/infisical-client-secret.cred' "$DROPIN"
}

t_unit_verify() {
  command -v systemd-analyze >/dev/null || return 0
  # Verify against the host's unit set plus stand-ins for what a test
  # machine lacks: docker.service and the installed script.
  mkdir "$T/u"
  sed 's|^ExecStart=.*|ExecStart=/bin/true %i|' "$UNIT" >"$T/u/infisical-env@.service"
  printf '[Service]\nExecStart=/bin/true\n' >"$T/u/docker.service"
  SYSTEMD_UNIT_PATH="$T/u:" systemd-analyze verify 'infisical-env@demo.service' >"$T/out" 2>&1
  check "systemd-analyze reports nothing about our unit: $(grep -F 'infisical-env@' "$T/out" | head -3)" \
    bash -c "! grep -qF 'infisical-env@' '$T/out'"
}

t_install_prefix() {
  "$ROOT/install.sh" --prefix "$T/root" --tpm >"$T/out" 2>"$T/err"
  rc=$?
  check "install exits 0: $(cat "$T/err")" test "$rc" -eq 0
  check "script 755" installed_mode usr/local/bin/infisical-env 755
  check "seal helper 755" installed_mode usr/local/bin/infisical-env-seal 755
  check "unit 644" installed_mode 'etc/systemd/system/infisical-env@.service' 644
  check "drop-in 644" installed_mode 'etc/systemd/system/infisical-env@.service.d/credential.conf' 644
  check "global conf 600" installed_mode etc/infisical-env/infisical-env.conf 600
  check "config dir 700" installed_mode etc/infisical-env 700
  echo '# edited by the admin' >>"$T/root/etc/infisical-env/infisical-env.conf"
  "$ROOT/install.sh" --prefix "$T/root" --tpm >/dev/null 2>&1
  check "second run keeps the edited conf" grep -qF 'edited by the admin' "$T/root/etc/infisical-env/infisical-env.conf"
}

t_install_no_tpm() {
  "$ROOT/install.sh" --prefix "$T/root" --no-tpm >"$T/out" 2>"$T/err"
  rc=$?
  check "install exits 0: $(cat "$T/err")" test "$rc" -eq 0
  check "unit installed" test -f "$T/root/etc/systemd/system/infisical-env@.service"
  check "no credential drop-in" test ! -e "$T/root/etc/systemd/system/infisical-env@.service.d/credential.conf"
  check "tells the admin about CLIENT_SECRET_FILE" grep -qF 'CLIENT_SECRET_FILE' "$T/out"
}

t_install_switch_to_no_tpm_removes_dropin() {
  "$ROOT/install.sh" --prefix "$T/root" --tpm >/dev/null 2>&1
  "$ROOT/install.sh" --prefix "$T/root" --no-tpm >/dev/null 2>&1
  check "drop-in removed" test ! -e "$T/root/etc/systemd/system/infisical-env@.service.d/credential.conf"
}

t_install_bad_flag() {
  "$ROOT/install.sh" --prefix "$T/root" --bogus >/dev/null 2>&1
  rc=$?
  check "exit 2" test "$rc" -eq 2
  check "nothing installed" test ! -e "$T/root/usr"
}

t_uninstall() {
  "$ROOT/install.sh" --prefix "$T/root" --tpm >/dev/null 2>&1
  : >"$T/root/etc/infisical-env/demo.conf"
  mkdir -p "$T/root/etc/systemd/system/multi-user.target.wants"
  ln -s '../infisical-env@.service' "$T/root/etc/systemd/system/multi-user.target.wants/infisical-env@demo.service"
  "$ROOT/uninstall.sh" --prefix "$T/root" >"$T/out" 2>"$T/err"
  rc=$?
  check "uninstall exits 0: $(cat "$T/err")" test "$rc" -eq 0
  check "script removed" test ! -e "$T/root/usr/local/bin/infisical-env"
  check "seal helper removed" test ! -e "$T/root/usr/local/bin/infisical-env-seal"
  check "unit removed" test ! -e "$T/root/etc/systemd/system/infisical-env@.service"
  check "drop-in dir removed" test ! -e "$T/root/etc/systemd/system/infisical-env@.service.d"
  check "enabled instance link removed" test ! -L "$T/root/etc/systemd/system/multi-user.target.wants/infisical-env@demo.service"
  check "configuration kept" test -f "$T/root/etc/infisical-env/demo.conf"
}

# Stand-ins for the systemd tools. "systemd-creds has-tpm2" answers as real
# machines do, selected by STUB_TPM:
#   yes         everything present, exit 0
#   nofirmware  a BIOS-booted VM with a virtual TPM: usable, but "partial", exit 1
#   no          no TPM device at all, exit 27
# "systemd-analyze has-tpm2" plays systemd 255, where that verb does not exist.
seal_stubs() {
  mkdir "$T/sealbin"
  cat >"$T/sealbin/systemd-analyze" <<STUB
#!/bin/sh
echo "Unknown command verb 'has-tpm2'." >&2
exit 1
STUB
  cat >"$T/sealbin/systemd-creds" <<STUB
#!/bin/sh
printf 'systemd-creds ARGV: %s\n' "\$*" >>"$STUB_LOG"
if [ "\$1" = has-tpm2 ]; then
  case "\${STUB_TPM:-yes}" in
    yes) printf 'yes\n+firmware\n+driver\n+system\n+subsystem\n+libraries\n'; exit 0 ;;
    nofirmware) printf 'partial\n-firmware\n+driver\n+system\n+subsystem\n+libraries\n'; exit 1 ;;
    *) printf 'partial\n-firmware\n-driver\n+system\n-subsystem\n-libraries\n'; exit 27 ;;
  esac
fi
for last in "\$@"; do :; done
cat >"\$last"
STUB
  chmod +x "$T/sealbin"/*
}

t_install_detects_tpm_without_firmware_support() {
  seal_stubs
  env -i PATH="$T/sealbin:/usr/bin:/bin" STUB_LOG="$STUB_LOG" STUB_TPM=nofirmware \
    "$ROOT/install.sh" --prefix "$T/root" >"$T/out" 2>"$T/err"
  check "drop-in installed" test -f "$T/root/etc/systemd/system/infisical-env@.service.d/credential.conf"
  check "reports TPM mode" grep -qF 'TPM 2.0 detected' "$T/out"
}

t_seal_tpm_without_firmware_support() {
  seal_stubs
  printf '%s\n' "$SECRET" | env -i PATH="$T/sealbin:/usr/bin:/bin" STUB_LOG="$STUB_LOG" STUB_TPM=nofirmware \
    "$ROOT/bin/infisical-env-seal" --output "$T/store/x.cred" >"$T/out" 2>"$T/err"
  rc=$?
  check "exit 0: $(cat "$T/err")" test "$rc" -eq 0
  check "credential written" file_is "$T/store/x.cred" "$SECRET"
}

t_install_autodetects_tpm() {
  seal_stubs
  env -i PATH="$T/sealbin:/usr/bin:/bin" STUB_LOG="$STUB_LOG" \
    "$ROOT/install.sh" --prefix "$T/root" >"$T/out" 2>"$T/err"
  check "TPM present: drop-in installed" test -f "$T/root/etc/systemd/system/infisical-env@.service.d/credential.conf"
  env -i PATH="$T/sealbin:/usr/bin:/bin" STUB_LOG="$STUB_LOG" STUB_TPM=no \
    "$ROOT/install.sh" --prefix "$T/root2" >"$T/out" 2>"$T/err"
  check "no TPM: no drop-in" test ! -e "$T/root2/etc/systemd/system/infisical-env@.service.d/credential.conf"
  check "says which mode it chose" grep -qiF 'tpm' "$T/out"
}

t_seal() {
  seal_stubs
  printf '%s\n' "$SECRET" | env -i PATH="$T/sealbin:/usr/bin:/bin" STUB_LOG="$STUB_LOG" \
    "$ROOT/bin/infisical-env-seal" --output "$T/store/x.cred" >"$T/out" 2>"$T/err"
  rc=$?
  check "exit 0: $(cat "$T/err")" test "$rc" -eq 0
  check "encrypts with the TPM, no PCR binding, right name" log_has \
    'encrypt --with-key=tpm2 --tpm2-pcrs= --name=infisical-client-secret -'
  check "secret went in on stdin" file_is "$T/store/x.cred" "$SECRET"
  check "secret not in argv" argv_lacks "$SECRET"
  check "secret not echoed" bash -c "! grep -qF '$SECRET' '$T/out' '$T/err'"
  check "credential file 600" mode_is "$T/store/x.cred" 600
  check "store dir 700" mode_is "$T/store" 700
}

t_seal_no_tpm() {
  seal_stubs
  printf '%s\n' "$SECRET" | env -i PATH="$T/sealbin:/usr/bin:/bin" STUB_LOG="$STUB_LOG" STUB_TPM=no \
    "$ROOT/bin/infisical-env-seal" --output "$T/store/x.cred" >"$T/out" 2>"$T/err"
  rc=$?
  check "exit 1" test "$rc" -eq 1
  check "nothing written" test ! -e "$T/store/x.cred"
  check "says no TPM" err_has 'TPM'
}

t_seal_empty_secret() {
  seal_stubs
  printf '\n' | env -i PATH="$T/sealbin:/usr/bin:/bin" STUB_LOG="$STUB_LOG" \
    "$ROOT/bin/infisical-env-seal" --output "$T/store/x.cred" >"$T/out" 2>"$T/err"
  rc=$?
  check "exit 1" test "$rc" -eq 1
  check "nothing written" test ! -e "$T/store/x.cred"
}

# ---------------------------------------------------------------- runner

filter="${1-}"
for t in $(declare -F | awk '{print $3}' | grep '^t_'); do
  [[ -n $filter && $t != *"$filter"* ]] && continue
  problems=()
  setup
  "$t"
  teardown
  if ((${#problems[@]} == 0)); then
    echo "ok   $t"
    pass=$((pass + 1))
  else
    echo "FAIL $t"
    printf '       - %s\n' "${problems[@]}"
    fail=$((fail + 1))
  fi
done

echo "$pass passed, $fail failed"
((fail == 0))
