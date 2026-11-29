# The alock demo, recorded with VHS (https://github.com/charmbracelet/vhs).
#
#   just demo            # or: vhs demo/alock.tape, from the repository root
#
# The screenplay, subtitles and pauses included, is demo/play.sh. This file
# only sets the window and waits for the last subtitle.

Output demo/alock.gif
Output demo/alock.mp4

Require bash
Require bundle
Require git

Set Shell "bash"
Set FontFamily "JetBrains Mono"
Set FontSize 18
Set Width 1400
Set Height 820
Set Padding 24
Set Theme "Catppuccin Mocha"
Set WindowBar Colorful
Set TypingSpeed 0ms
Set WaitTimeout 180s

Hide
Type "bash demo/play.sh; exit"
Enter
Sleep 2s
Show

Wait+Screen /github\.com\/kigster\/agent-lock/
Sleep 4s
