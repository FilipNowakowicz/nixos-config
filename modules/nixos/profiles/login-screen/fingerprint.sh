# shellcheck shell=bash
# The fingerprint half of a login, run by pam_exec. Success (0) logs the user
# in, so only an exact match result may reach it.
#
# pam_fprintd holds PAM until a finger or its timeout, and greetd cannot cancel
# it, so a typed password would wait. This gives up as soon as the login screen
# creates $PASSWORD_FLAG, and PAM moves on to the password.
: "${PAM_USER:?}" "${PASSWORD_FLAG:?}"

result=$(mktemp)
verify=
trap '[[ -z $verify ]] || kill "$verify" 2>/dev/null; rm -f "$result"' EXIT

for _ in 1 2 3 4 5; do
  [[ ! -e $PASSWORD_FLAG ]] || exit 1
  fprintd-verify -- "$PAM_USER" >"$result" 2>&1 &
  verify=$!
  while kill -0 "$verify" 2>/dev/null; do
    [[ ! -e $PASSWORD_FLAG ]] || exit 1
    sleep 0.1
  done
  verify=
  if grep -qxF 'Verify result: verify-match (done)' "$result"; then
    exit 0
  elif grep -qF 'verify-no-match' "$result"; then
    # pam_exec passes this on, and the login screen shows it.
    echo "Fingerprint not recognised"
  else
    # No reader, no enrolled finger, or the reader failed.
    exit 1
  fi
done
exit 1
