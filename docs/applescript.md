# AppleScript

Moth exposes a scripting dictionary in Script Editor through **File → Open
Dictionary…**. Terminal windows contain tabs, and tabs contain panes. Each tab
and pane has a stable text `id`, a `name`, read-only `contents` including
scrollback, and a read-only `busy` property. `busy` is false when shell integration
reports an input prompt; without shell integration it remains true.

Run a command in a new window:

```applescript
tell application "Moth"
    activate
    set sessionTab to do script "pwd"
    return id of sessionTab
end tell
```

Target an existing session:

```applescript
tell application "Moth"
    do script "git status --short" in selected tab of front window
    return contents of selected pane of selected tab of front window
end tell
```

`do script` accepts a window, tab or pane after `in`. A window targets its
selected tab; a tab targets its selected pane. Input goes only to that pane,
including when the tab broadcasts keyboard input. Input is followed by Enter
and uses the pane's configured text encoding. Completion of `do script` means
input was sent, rather than that the shell command has finished.

Use `pane id "UUID" of tab id "UUID" of window 1` to address a particular
session after reordering tabs or panes. Closed or unavailable sessions report
an AppleScript error. Omitting the command text opens a new empty terminal
window. `selected tab` is writable; a tab must belong to the target window.

Window properties include `name`, `id`, `index`, `bounds` and `visible`.
Closing a window or quitting uses Moth's normal confirmation behaviour.
