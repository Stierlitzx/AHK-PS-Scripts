#Requires AutoHotkey v2
#SingleInstance Force

; ── Path constants ────────────────────────────────────────────────────────────
global g_TempText      := A_Temp "\gemini_input.txt"
global g_TempImage     := A_Temp "\gemini_image.jpg"
global g_TempHtml      := A_Temp "\gemini_input.html"
global g_Output        := A_Temp "\gemini_output.txt"
global g_Lock          := A_Temp "\gemini.lock"
global g_ErrorLog      := A_Temp "\gemini_error.log"
global g_PsScript      := A_ScriptDir "\gemini.ps1"
global g_Backend       := "groq"   ; every launch starts on Groq: not everyone has Claude
global g_ToolTipTimer  := 0
global g_MouseWatcher  := 0
global g_MouseOriginX  := 0
global g_MouseOriginY  := 0

; ── Hotkeys ───────────────────────────────────────────────────────────────────
;   Ctrl+2  →  casual   3-5 sentence natural answer  → clipboard only (no tooltip)
;   Ctrl+3  →  single   one letter e.g. "B"          → clipboard + tooltip
;   Ctrl+4  →  multi    letters e.g. "A, C"          → clipboard + tooltip
;   Ctrl+5  →  wiki     full encyclopedia answer     → clipboard only (no tooltip)
;   Ctrl+6  →  code     Python/C solution code only  → clipboard only (no tooltip)
;   Ctrl+7  →  dropdown option per blank e.g. "1: PCIe bus" → clipboard + tooltip
;              (options come from the HTML the browser put in the clipboard)
;   Ctrl+8  →  fill     exact case-sensitive text per blank field e.g. "1: 6"
;                       (one blank: just the value)  → clipboard + tooltip
;   Ctrl+9  →  re-read  last result, no API call     → clipboard + tooltip
;   Ctrl+0  →  switch backend Groq -> Claude Haiku -> Claude Sonnet (until the script restarts)
;   Keys are bound by key code (vk30-vk39 = top-row 0-9), not by character,
;   so they work in any keyboard layout (in Kazakh the top row types letters).

^vk30:: {
    global g_Backend
    static order := ["groq", "haiku", "sonnet"]
    next := "groq"
    for i, name in order
        if (g_Backend = name)
            next := order[Mod(i, order.Length) + 1]
    g_Backend := next
    ShowToolTip(g_Backend = "haiku" ? "Claude Haiku" : g_Backend = "sonnet" ? "Claude Sonnet" : "Groq", 1200)
}

^vk32:: RunQuery("casual")
^vk33:: RunQuery("single")
^vk34:: RunQuery("multi")
^vk35:: RunQuery("wiki")
^vk36:: RunQuery("code")
^vk37:: RunQuery("dropdown")
^vk38:: RunQuery("fill")

^vk39:: {
    global g_Output
    if !FileExist(g_Output) {
        ShowToolTip("No previous result found.", 3000)
        return
    }
    result := Trim(FileRead(g_Output, "UTF-8"))
    if StrLen(result) = 0 {
        ShowToolTip("Last output file is empty.", 3000)
        return
    }
    A_Clipboard := result
    ShowToolTip(result, 5000)
    SoundBeep(1000, 80)
}

; ── Core dispatcher ───────────────────────────────────────────────────────────
RunQuery(mode) {
    global g_TempText, g_TempImage, g_TempHtml, g_Output, g_Lock, g_ErrorLog, g_PsScript, g_Backend

    ; 1. Clean stale files
    for path in [g_TempImage, g_TempHtml, g_Output, g_Lock] {
        if FileExist(path)
            FileDelete(path)
    }

    ; 2. Read whatever is already in the clipboard (text or image — user put it there)
    ;    No Ctrl+C — we never interfere with the user's selection or active window.
    clipText := A_Clipboard

    ; 3. Write text to input file (may be empty if clipboard holds an image)
    if FileExist(g_TempText)
        FileDelete(g_TempText)
    if clipText != ""
        FileAppend(clipText, g_TempText, "UTF-8")

    ; 3b. Dropdown/fill modes: plain clipboard text has no dropdown options and
    ;     no marks where input fields are; the HTML copy of the page keeps both.
    if (mode = "dropdown" || mode = "fill") {
        clipHtml := GetClipboardHtml()
        if clipHtml != ""
            FileAppend(clipHtml, g_TempHtml, "UTF-8")
    }

    ; 4. Capture clipboard image synchronously
    ;    -STA flag is REQUIRED: Clipboard COM calls need Single-Threaded Apartment.
    ;    Without -STA, GetImage() always returns null even when an image is present.
    imageCapCmd := 'powershell -STA -NoProfile -WindowStyle Hidden -Command "'
        . 'Add-Type -AssemblyName System.Windows.Forms; '
        . 'Add-Type -AssemblyName System.Drawing; '
        . '$img = [System.Windows.Forms.Clipboard]::GetImage(); '
        . 'if ($img -ne $null) { '
        .     '$bmp = New-Object System.Drawing.Bitmap($img); '
        .     '$bmp.Save(\"' . g_TempImage . '\", [System.Drawing.Imaging.ImageFormat]::Jpeg); '
        .     '$bmp.Dispose(); $img.Dispose() '
        . '}"'
    RunWait(imageCapCmd, , "Hide")

    ; 5. Run PS backend — blocks until exit
    psCmd := 'powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden'
        . ' -File "' . g_PsScript . '" -Mode ' . mode . ' -Backend ' . g_Backend
    exitCode := RunWait(psCmd, , "Hide")

    ; 6. Orphaned lock cleanup
    if FileExist(g_Lock)
        FileDelete(g_Lock)

    ; 7. Read result
    result := ""
    if FileExist(g_Output)
        result := Trim(FileRead(g_Output, "UTF-8"))

    ; 8. Error handling
    if StrLen(result) = 0 {
        errDetail := ""
        if FileExist(g_ErrorLog)
            errDetail := "`n" . Trim(FileRead(g_ErrorLog, "UTF-8"))
        ShowToolTip("Error: empty response (exit " . exitCode . ")" . errDetail, 8000)
        SoundBeep(400, 300)
        return
    }

    if result ~= "^Error:" {
        ShowToolTip(result, 8000)
        SoundBeep(400, 300)
        return
    }

    ; 9. Success
    A_Clipboard := result
    SoundBeep(1500, 120)

    if (mode = "casual" || mode = "wiki" || mode = "code") {
        ; Casual/wiki/code: clipboard only, no tooltip — answer is long, just Ctrl+V it
        return
    }

    ShowToolTip(result, 5000)
}

; ── Clipboard "HTML Format" (CF_HTML, always UTF-8) ───────────────────────────
GetClipboardHtml() {
    fmt := DllCall("RegisterClipboardFormat", "Str", "HTML Format", "UInt")
    if !DllCall("IsClipboardFormatAvailable", "UInt", fmt)
        return ""
    if !DllCall("OpenClipboard", "Ptr", A_ScriptHwnd)
        return ""
    html := ""
    hData := DllCall("GetClipboardData", "UInt", fmt, "Ptr")
    if hData {
        size := DllCall("GlobalSize", "Ptr", hData, "UPtr")
        pData := DllCall("GlobalLock", "Ptr", hData, "Ptr")
        if pData {
            html := StrGet(pData, size, "UTF-8")
            DllCall("GlobalUnlock", "Ptr", hData)
        }
    }
    DllCall("CloseClipboard")
    return html
}

; ── ToolTip with auto-clear + mouse-move dismiss ──────────────────────────────
ShowToolTip(text, durationMs := 5000) {
    global g_ToolTipTimer, g_MouseWatcher, g_MouseOriginX, g_MouseOriginY

    display := StrLen(text) > 800 ? SubStr(text, 1, 797) . "..." : text
    ToolTip(display)

    if g_ToolTipTimer {
        SetTimer(g_ToolTipTimer, 0)
        g_ToolTipTimer := 0
    }
    if g_MouseWatcher {
        SetTimer(g_MouseWatcher, 0)
        g_MouseWatcher := 0
    }

    MouseGetPos(&g_MouseOriginX, &g_MouseOriginY)

    g_ToolTipTimer := ClearToolTip
    SetTimer(g_ToolTipTimer, -durationMs)

    g_MouseWatcher := WatchMouse
    SetTimer(g_MouseWatcher, 100)
}

WatchMouse() {
    global g_MouseWatcher, g_MouseOriginX, g_MouseOriginY
    MouseGetPos(&cx, &cy)
    if (Abs(cx - g_MouseOriginX) > 10 || Abs(cy - g_MouseOriginY) > 10)
        ClearToolTip()
}

ClearToolTip() {
    global g_ToolTipTimer, g_MouseWatcher
    ToolTip()
    if g_ToolTipTimer {
        SetTimer(g_ToolTipTimer, 0)
        g_ToolTipTimer := 0
    }
    if g_MouseWatcher {
        SetTimer(g_MouseWatcher, 0)
        g_MouseWatcher := 0
    }
}
