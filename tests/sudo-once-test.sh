#!/usr/bin/env bash
# lib/ccm_sudo_once.sh: Ctrl-C at the sudo password prompt means "no root" and the caller goes on (install.sh promises
# "Ctrl-C = skipped"). Ctrl-C is imitated by a stand-in sudo that sends SIGINT to its whole process group, as a terminal
# does; each probe runs in its own session (setsid), so the signal never reaches this test. The control probe calls
# the stand-in without the helper and must die there - it proves the imitation really kills a caller.
# No setsid (macOS): SKIP. Last line: sudo-once-test: N pass, M fail.
set -u
HERE=$(cd "$(dirname "$0")" && pwd); LIB="$HERE/../lib/ccm_sudo_once.sh"
command -v setsid >/dev/null 2>&1 || { echo "sudo-once-test: SKIP (no setsid here) - 0 pass, 0 fail"; exit 0; }
T=$(mktemp -d) && [[ -d "$T" && "$T" != / ]] || { echo "sudo-once-test: no temp dir" >&2; exit 2; }
trap 'rm -rf "$T"' EXIT   # the temp dir this test made
pass=0; fail=0
ok() { if eval "$2"; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $1"; echo "${out:-}" | sed 's/^/   /'; fi; }
printf '#!/bin/sh\nkill -INT 0\nsleep 2\nexit 1\n' > "$T/sudo-ctrlc"
printf '#!/bin/sh\nexit 0\n' > "$T/sudo-yes"
printf '#!/bin/sh\nexit 1\n' > "$T/sudo-wrong"
chmod +x "$T/sudo-ctrlc" "$T/sudo-yes" "$T/sudo-wrong"
probe() {   # probe <stand-in> : the helper, then a line that shows the caller is still alive
  CCM_TEST=1 CCM_SUDO_CMD="$T/$1" LIB="$LIB" setsid "$BASH" -c '. "$LIB"; if ccm_sudo_once; then r=0; else r=1; fi; echo "still here rc=$r"' 2>&1 </dev/null
}
out=$(probe sudo-ctrlc)
ok "1 Ctrl-C at the prompt: the caller goes on, no root (rc 1)" 'grep -qx "still here rc=1" <<<"$out"'
out=$(CCM_SUDO_CMD="$T/sudo-ctrlc" setsid "$BASH" -c '"$CCM_SUDO_CMD" -v; echo "still here"' 2>&1 </dev/null)
ok "2 control: the same Ctrl-C without the helper stops the caller" '! grep -q "still here" <<<"$out"'
out=$(probe sudo-yes)
ok "3 the right password: root (rc 0)" 'grep -qx "still here rc=0" <<<"$out"'
out=$(probe sudo-wrong)
ok "4 a wrong password: no root (rc 1)" 'grep -qx "still here rc=1" <<<"$out"'
out=$(CCM_TEST=1 CCM_SUDO_CMD="$T/sudo-yes" LIB="$LIB" setsid "$BASH" -c '. "$LIB"; ccm_sudo_once; trap -p INT; echo "trap done"' 2>&1 </dev/null)
ok "5 the INT trap is put back afterwards (none left)" '[ "$out" = "trap done" ]'
mkdir -p "$T/pathbin"; printf '#!/bin/sh\necho called >> "%s/real-sudo.log"\nexit 0\n' "$T" > "$T/pathbin/sudo"; chmod +x "$T/pathbin/sudo"
out=$(CCM_TEST=1 PATH="$T/pathbin:$PATH" LIB="$LIB" setsid "$BASH" -c '. "$LIB"; if ccm_sudo_once; then echo rc=0; else echo rc=1; fi' 2>&1 </dev/null)
ok "6 under tests without a stand-in the sudo on PATH is never called: no root" '[ "$out" = rc=1 ] && [ ! -e "$T/real-sudo.log" ]'
echo "sudo-once-test: $pass pass, $fail fail"; [ $fail = 0 ]
