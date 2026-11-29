# ccm_sudo_once: ask for the sudo password once (sudo -v). Ctrl-C at the prompt means "no root": it returns 1 and the
# caller goes on - without the trap, Ctrl-C would stop the whole script that sourced this half-way.
# Under tests (CCM_TEST=1) only CCM_SUDO_CMD (a stand-in) is called, never sudo. Sourced by install.sh; bash 3.2 safe.
ccm_sudo_once() {
  local s=sudo rc=0
  if [[ "${CCM_TEST:-}" == 1 ]]; then [[ -n "${CCM_SUDO_CMD:-}" ]] || return 1; s=$CCM_SUDO_CMD; fi   # a test never asks the real sudo
  CCM_SUDO_INT=0
  trap 'CCM_SUDO_INT=1' INT
  "$s" -v || rc=$?
  trap - INT
  [[ $CCM_SUDO_INT -eq 0 && $rc -eq 0 ]]
}
