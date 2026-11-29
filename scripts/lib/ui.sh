# Homebrew-inspired terminal UI helpers for scripts/*.
# Colors follow brew's Formatter/headline (blue ==> for sections, green for primary).
# Disable with NO_COLOR=1 or a non-TTY.

hl_tty_color() {
  local fd="${1:-1}"
  [[ -z "${NO_COLOR:-}" && "${TERM:-}" != "dumb" && -t "$fd" ]]
}

# Section headline: blue ==> + bold title (brew ohai).
hl_ohai() {
  if hl_tty_color 1; then
    printf '\033[34m==>\033[0m \033[1m%s\033[0m\n' "$*"
  else
    printf '==> %s\n' "$*"
  fi
}

# Primary action headline: green ==> + bold title (brew oh1).
hl_oh1() {
  if hl_tty_color 1; then
    printf '\033[32m==>\033[0m \033[1m%s\033[0m\n' "$*"
  else
    printf '==> %s\n' "$*"
  fi
}

# Warning on stderr (brew opoo).
hl_opoo() {
  if hl_tty_color 2; then
    printf '\033[33mWarning:\033[0m %s\n' "$*" >&2
  else
    printf 'Warning: %s\n' "$*" >&2
  fi
}

# Error on stderr (brew onoe).
hl_onoe() {
  if hl_tty_color 2; then
    printf '\033[31mError:\033[0m %s\n' "$*" >&2
  else
    printf 'Error: %s\n' "$*" >&2
  fi
}

# Success line with checkmark when TTY (brew pretty_installed).
hl_pretty_installed() {
  if ! hl_tty_color 1; then
    printf '%s\n' "$*"
  elif [[ -n "${HL_NO_EMOJI:-}" ]]; then
    printf '\033[32m\033[1m%s (ok)\033[0m\n' "$*"
  else
    printf '\033[1m%s \033[32m✔\033[0m\n' "$*"
  fi
}

hl_bold() {
  if hl_tty_color 1; then
    printf '\033[1m%s\033[0m' "$*"
  else
    printf '%s' "$*"
  fi
}
