#!/usr/bin/env bash
# xdg-desktop-portal-hyprland share picker hook.
#
# The Lumen recorder (quickshell ScreenRec) records a single window through the
# screencast portal. It picks the window in its own Snip selector first, writes
# that window's Hyprland address to $XDG_RUNTIME_DIR/lumen-share-window, then
# starts `gpu-screen-recorder -w portal`. xdph runs this script as its picker:
# when a fresh request is waiting, answer with that window straight away (no
# second picker); otherwise hand over to the stock hyprland-share-picker so
# browser / app screen sharing is unchanged.
#
# XDPH_WINDOW_SHARING_LIST entries: <handle>[HC>]<class>[HT>]<title>[HE>]<address, decimal>[HA>]

req="${XDG_RUNTIME_DIR:-/tmp}/lumen-share-window"

if [ -f "$req" ]; then
  age=$(( $(date +%s) - $(stat -c %Y "$req" 2>/dev/null || echo 0) ))
  addr=$(head -n1 "$req")
  rm -f -- "$req"
  if [ "$age" -le 5 ] && [[ "$addr" =~ ^0x[0-9a-fA-F]+$ ]]; then
    want=$(( addr ))
    list="${XDPH_WINDOW_SHARING_LIST//\[HA>\]/$'\n'}"
    while IFS= read -r entry; do
      [ -n "$entry" ] || continue
      handle="${entry%%\[HC>\]*}"
      waddr="${entry##*\[HE>\]}"
      if [ "$waddr" = "$want" ]; then
        echo "[SELECTION]/window:$handle"
        exit 0
      fi
    done <<< "$list"
  fi
fi

exec hyprland-share-picker "$@"
