#!/bin/bash
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="$SCRIPT_DIR/configs/denon.conf"

if [[ ! -r "$CONFIG_FILE" ]]; then
  echo "Cannot read Denon config: $CONFIG_FILE" >&2
  exit 1
fi

source "$CONFIG_FILE"

: "${DENON_IP:?Set DENON_IP in $CONFIG_FILE}"
: "${DENON_PID:?Set DENON_PID in $CONFIG_FILE}"
: "${DENON_PORT:?Set DENON_PORT in $CONFIG_FILE}"

send() {
  printf '%s\n' "$1" | nc -w 1 "$DENON_IP" "$DENON_PORT"
}

case "$1" in
  vol)      send "heos://player/set_volume?pid=$DENON_PID&level=$2" ;;
  up)       send "heos://player/volume_up?pid=$DENON_PID&step=${2:-3}" ;;
  down)     send "heos://player/volume_down?pid=$DENON_PID&step=${2:-3}" ;;
  mute)     send "heos://player/toggle_mute?pid=$DENON_PID" ;;
  hdmi)     send "heos://browse/play_input?pid=$DENON_PID&input=inputs/hdmi_in_1" ;;
  tv)       send "heos://browse/play_input?pid=$DENON_PID&input=inputs/tv" ;;
  aux)      send "heos://browse/play_input?pid=$DENON_PID&input=inputs/aux_in_1" ;;
  opt)      send "heos://browse/play_input?pid=$DENON_PID&input=inputs/optical_in_1" ;;
  bt)       send "heos://browse/play_input?pid=$DENON_PID&input=inputs/bluetooth" ;;
  play)     send "heos://player/set_play_state?pid=$DENON_PID&state=play" ;;
  pause)    send "heos://player/set_play_state?pid=$DENON_PID&state=pause" ;;
  status)   send "heos://player/get_volume?pid=$DENON_PID" && send "heos://player/get_now_playing_media?pid=$DENON_PID" ;;
  *)        echo "Usage: denon {vol <0-100>|up|down|mute|hdmi|tv|aux|opt|bt|play|pause|status}" ;;
esac
