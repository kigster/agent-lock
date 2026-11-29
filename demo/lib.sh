#!/usr/bin/env bash
# vim: ft=bash
#
# The screenplay helpers for demo/play.sh: a fixed subtitle row, typed
# commands, and pauses. Sourced, never run.
#
# The bottom two rows of the terminal are taken out of the scroll region, so
# a subtitle stays where it is while the commands above it scroll. Every
# timing is an environment variable, so a rehearsal can run at full speed:
#
#   DEMO_TYPE_DELAY=0 DEMO_PAUSE_SCALE=0 bash demo/play.sh

DEMO_TYPE_DELAY=${DEMO_TYPE_DELAY:-0.035} # seconds per typed character
DEMO_PAUSE_SCALE=${DEMO_PAUSE_SCALE:-1}   # multiplies every pause

readonly DEMO_PROMPT=$'\e[1;32m❯\e[0m '
readonly DEMO_CAPTION_STYLE=$'\e[1;38;5;230;48;5;24m'
readonly DEMO_RULE_STYLE=$'\e[38;5;24m'
readonly DEMO_RESET=$'\e[0m'

# @return the number of rows the commands may scroll in
demo.scroll_rows() { echo $(($(tput lines) - 2)); }

# Clears the screen and reserves the bottom two rows for the subtitle.
demo.start() {
  printf '\e[2J\e[1;%dr\e[H' "$(demo.scroll_rows)"
  trap demo.finish EXIT
}

# Gives the whole screen back to the shell.
demo.finish() { printf '\e[r\e[%d;1H\n' "$(tput lines)"; }

# Replaces the subtitle. The cursor is saved and restored around the drawing,
# so the command area does not notice.
#
# @param $* the subtitle text
demo.caption() {
  local cols rows text
  cols=$(tput cols)
  rows=$(tput lines)
  text=" $* "
  printf '\e7'
  printf '\e[%d;1H\e[2K%s%s%s' "$((rows - 1))" "$DEMO_RULE_STYLE" "$(printf '─%.0s' $(seq 1 "$cols"))" "$DEMO_RESET"
  printf '\e[%d;1H\e[2K%s%-*s%s' "$rows" "$DEMO_CAPTION_STYLE" "$cols" "${text:0:cols}" "$DEMO_RESET"
  printf '\e8'
}

# @param $1 seconds, before DEMO_PAUSE_SCALE
demo.pause() { sleep "$(echo "$1 * $DEMO_PAUSE_SCALE" | bc -l)"; }

# The exit status of the last command shown, so that a shown `echo $?`
# reports that command rather than the pause that followed it.
DEMO_STATUS=0

# @return DEMO_STATUS, as its own exit status
demo.last_status() { return "$DEMO_STATUS"; }

# Types a command after the prompt one character at a time, then runs it in
# this shell, so `alock` and the variables in front of it are the real thing.
#
# @param $1 the command line, exactly as it is shown
demo.run() {
  local line=$1 i
  printf '%s' "$DEMO_PROMPT"
  for ((i = 0; i < ${#line}; i++)); do
    printf '%s' "${line:i:1}"
    sleep "$DEMO_TYPE_DELAY"
  done
  demo.pause 0.4
  printf '\n'
  demo.last_status
  eval "$line"
  DEMO_STATUS=$?
  demo.pause 0.3
}

# A blank prompt line between scenes.
demo.gap() { printf '\n'; }
