MESSAGE="${1:-}"
unset GTK_IM_MODULE

if [ "${SSH_ASKPASS_PROMPT:-}" = "none" ]; then
  if [ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]; then
    zenity --info --no-markup --title="SSH Notice" --text="$MESSAGE" --width=450
  elif [ -w /dev/tty ] && (exec >/dev/tty) 2>/dev/null; then
    printf '%s\n' "$MESSAGE" >/dev/tty
  fi
  exit 0
elif [ "${SSH_ASKPASS_PROMPT:-}" = "confirm" ] || printf '%s' "$MESSAGE" | grep -qiE "Allow use of key"; then
  zenity --question \
    --no-markup \
    --title="SSH Key Authorization" \
    --text="$MESSAGE

Allow this operation?" \
    --ok-label="Allow" \
    --cancel-label="Deny" \
    --icon="security-high-symbolic" \
    --width=450
else
  is_secret=0
  if printf '%s' "$MESSAGE" | grep -qiE "(^|[^[:alnum:]])(passphrase|password|pin|code|secret|token)([^[:alnum:]]|$)"; then
    is_secret=1
  fi

  if [ -r /dev/tty ] && [ -w /dev/tty ] && (exec </dev/tty >/dev/tty) 2>/dev/null; then
    if [ "$is_secret" = 1 ]; then
      read -rs -p "$MESSAGE" response </dev/tty
      printf '\n' >/dev/tty
    else
      read -r -p "$MESSAGE" response </dev/tty
    fi
    printf '%s\n' "$response"
  else
    extra=()
    [ "$is_secret" = 1 ] && extra+=(--hide-text)
    zenity --entry \
      --no-markup \
      --title="SSH Authentication" \
      --text="$MESSAGE" \
      "${extra[@]}"
  fi
fi
