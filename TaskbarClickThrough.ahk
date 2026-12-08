#Requires AutoHotkey v2.0 64-bit
#SingleInstance Force

; SPDX-License-Identifier: MIT
; UI Automation and the window region use physical screen pixels.
DllCall("SetThreadDpiAwarenessContext", "Ptr", -4, "Ptr")
taskbar := TaskbarClickThrough()
workArea := TaskbarWorkArea()
A_IconTip := "任务栏铺底与点击穿透"
A_TrayMenu.Delete()
A_TrayMenu.Add("退出并恢复任务栏", (*) => ExitApp())
OnExit(RestoreTaskbar)
OnMessage(0x218, OnPowerBroadcast)
RefreshTaskbar()
SetTimer(RefreshTaskbar, 500)

RefreshTaskbar(forceWorkArea := false) {
    global taskbar, workArea
    static nextWorkAreaCheck := 0

    if !taskbar.Update() {
        workArea.Restore()
        nextWorkAreaCheck := 0
        return
    }
    if forceWorkArea || A_TickCount >= nextWorkAreaCheck {
        workArea.Extend()
        nextWorkAreaCheck := A_TickCount + 10000
    }
}

RestoreTaskbar(*) {
    global taskbar, workArea
    try taskbar.Restore()
    finally workArea.Restore()
}

OnPowerBroadcast(event, *) {
    if event = 0x7 || event = 0x12 ; PBT_APMRESUMESUSPEND / PBT_APMRESUMEAUTOMATIC
        SetTimer(RefreshAfterResume, -2500)
}

RefreshAfterResume() => RefreshTaskbar(true)

ReadAppBar(message) {
    data := Buffer(48, 0) ; APPBARDATA, x64
    NumPut("UInt", data.Size, data)
    result := DllCall("shell32\SHAppBarMessage", "UInt", message, "Ptr", data, "UPtr")
    return {result: result, data: data}
}

class TaskbarWorkArea {
    saved := 0

    Extend() {
        bar := ReadAppBar(5) ; ABM_GETTASKBARPOS
        if !bar.result || NumGet(bar.data, 20, "UInt") != 3 ; ABE_BOTTOM
            return

        primary := MonitorGetPrimary()
        MonitorGet(primary, &monitorLeft, &monitorTop, &monitorRight, &monitorBottom)
        MonitorGetWorkArea(primary, &left, &top, &right, &bottom)
        barTop := NumGet(bar.data, 28, "Int")
        ; Extend only an inset that corresponds to this monitor's bottom taskbar.
        if NumGet(bar.data, 36, "Int") != monitorBottom || bottom != barTop || bottom >= monitorBottom
            return

        if this.Set(left, top, right, monitorBottom) {
            this.saved := {left: monitorLeft, top: monitorTop, right: monitorRight,
                bottom: monitorBottom, workBottom: bottom}
        }
    }

    Restore() {
        previous := this.saved
        if !previous
            return
        this.saved := 0
        primary := MonitorGetPrimary()
        MonitorGet(primary, &monitorLeft, &monitorTop, &monitorRight, &monitorBottom)
        MonitorGetWorkArea(primary, &left, &top, &right, &bottom)
        if monitorLeft = previous.left && monitorTop = previous.top && monitorRight = previous.right
            && monitorBottom = previous.bottom && bottom = monitorBottom && previous.workBottom > top {
            this.Set(left, top, right, previous.workBottom)
        }
    }

    Set(left, top, right, bottom) {
        rect := Buffer(16)
        NumPut("Int", left, "Int", top, "Int", right, "Int", bottom, rect)
        return DllCall("SystemParametersInfoW", "UInt", 0x2F, "UInt", 0, "Ptr", rect, "UInt", 0, "Int")
    }
}

class TaskbarClickThrough {
    static regionProperty := "Win11TaskbarClickThrough.Region.v1"
    hwnd := 0
    applied := 0
    restoreFull := false

    __New() {
        ; CUIAutomation / IUIAutomation. Cache the fields in the cross-process search.
        this.uia := ComObject("{FF48DBA4-60EF-4201-AA87-54103EEF594E}",
            "{30CBE57D-D9D0-452A-AB13-7AC5AC4825EE}")
        buttonType := Buffer(24, 0)
        NumPut("UShort", 3, buttonType, 0) ; VT_I4
        NumPut("Int", 50000, buttonType, 8) ; UIA_ButtonControlTypeId
        ComCall(23, this.uia, "Int", 30003, "Ptr", buttonType, "Ptr*", &condition := 0)
        this.condition := ComValue(13, condition, 1)
        ComCall(20, this.uia, "Ptr*", &cache := 0) ; CreateCacheRequest
        this.cache := ComValue(13, cache, 1)
        ComCall(11, this.cache, "Int", 0) ; AutomationElementMode_None
        for propertyId in [30001, 30011, 30022] ; bounds, automation ID, offscreen
            ComCall(3, this.cache, "Int", propertyId)
    }

    ReadButtons(hwnd) {
        ComCall(6, this.uia, "Ptr", hwnd, "Ptr*", &root := 0) ; ElementFromHandle
        root := ComValue(13, root, 1)
        ComCall(8, root, "Int", 4, "Ptr", this.condition, "Ptr", this.cache, "Ptr*", &elements := 0)
        elements := ComValue(13, elements, 1) ; FindAllBuildCache, TreeScope_Descendants
        ComCall(3, elements, "Int*", &count := 0)
        buttons := []
        bounds := Buffer(16)

        Loop count {
            ComCall(4, elements, "Int", A_Index - 1, "Ptr*", &element := 0)
            element := ComValue(13, element, 1)
            ComCall(70, element, "Int*", &offscreen := 0)
            if offscreen
                continue
            ComCall(75, element, "Ptr", bounds)
            rect := this.UnpackRect(bounds)
            if rect[3] <= rect[1] || rect[4] <= rect[2]
                continue
            ComCall(61, element, "Ptr*", &bstr := 0)
            try {
                id := bstr ? StrGet(bstr, "UTF-16") : ""
            } finally {
                DllCall("oleaut32\SysFreeString", "Ptr", bstr)
            }
            kind := id = "StartButton" ? "start" : id = "SystemTrayIcon" ? "tray" : "button"
            buttons.Push({kind: kind, rect: rect})
        }
        return buttons
    }

    UnpackRect(buf) {
        return [NumGet(buf, 0, "Int"), NumGet(buf, 4, "Int"),
            NumGet(buf, 8, "Int"), NumGet(buf, 12, "Int")]
    }

    WindowRect(hwnd) {
        buf := Buffer(16)
        if !DllCall("GetWindowRect", "Ptr", hwnd, "Ptr", buf, "Int")
            throw OSError()
        return this.UnpackRect(buf)
    }

    Update() {
        hwnd := DllCall("FindWindowW", "Str", "Shell_TrayWnd", "Ptr", 0, "Ptr")
        if hwnd != this.hwnd {
            this.Restore()
            this.hwnd := hwnd
        }
        if !hwnd
            return false

        current := TaskbarRegion()
        candidate := TaskbarRegion()
        try {
            r := this.WindowRect(hwnd)
            full := TaskbarRegion(0, 0, r[3] - r[1], r[4] - r[2])
            hasRegion := current.Read(hwnd)
            ownerTag := DllCall("GetPropW", "Ptr", hwnd, "Str", TaskbarClickThrough.regionProperty, "UPtr")
            if hasRegion && !this.applied && ownerTag && (ownerTag >> 1) = current.Fingerprint() {
                this.applied := current
                this.restoreFull := (ownerTag & 1) != 0
            }
            ; Leave Explorer in control of the reveal strip and unsupported edges.
            bar := ReadAppBar(5)
            if (ReadAppBar(4).result & 1) || !bar.result || NumGet(bar.data, 20, "UInt") != 3 {
                this.Restore()
                return false
            }
            isOurs := hasRegion && this.applied && current.Equals(this.applied)
            ; Explorer and other mods can set their own clipping (for example tablet mode).
            if hasRegion && !isOurs && !current.Equals(full) {
                this.applied := 0
                if ownerTag
                    DllCall("RemovePropW", "Ptr", hwnd, "Str", TaskbarClickThrough.regionProperty, "Ptr")
                return false
            }

            rtl := DllCall("GetWindowLongPtrW", "Ptr", hwnd, "Int", -20, "Ptr") & 0x00400000 ; WS_EX_LAYOUTRTL
            hasStart := hasTray := false
            for button in this.ReadButtons(hwnd) {
                b := button.rect
                l := Max(r[1], b[1]), t := Max(r[2], b[2])
                right := Min(r[3], b[3]), bottom := Min(r[4], b[4])
                if l >= right || t >= bottom
                    continue
                regionLeft := rtl ? r[3] - right : l - r[1]
                regionRight := rtl ? r[3] - l : right - r[1]
                candidate.Add(regionLeft, t - r[2], regionRight, bottom - r[2])
                hasStart := hasStart || button.kind = "start"
                hasTray := hasTray || button.kind = "tray"
            }
            if !hasStart || !hasTray {
                this.Restore()
                return false
            }
            if candidate.Equals(full) {
                this.Restore()
                return false
            }
            if hasRegion && current.Equals(candidate)
                return isOurs
            if !candidate.Apply(hwnd)
                return false
            if !isOurs
                this.restoreFull := hasRegion
            this.applied := candidate
            ; The property stays with this HWND if the script is terminated abruptly.
            ownerTag := (candidate.Fingerprint() << 1) | this.restoreFull
            DllCall("SetPropW", "Ptr", hwnd, "Str", TaskbarClickThrough.regionProperty, "UPtr", ownerTag, "Int")
            return true
        } catch as err {
            this.Restore()
            OutputDebug("Taskbar click-through: " err.Message)
            return false
        }
    }

    Restore() {
        if !this.applied
            return
        current := TaskbarRegion()
        if current.Read(this.hwnd) && current.Equals(this.applied) {
            if this.restoreFull {
                r := this.WindowRect(this.hwnd)
                TaskbarRegion(0, 0, r[3] - r[1], r[4] - r[2]).Apply(this.hwnd)
            } else {
                DllCall("SetWindowRgn", "Ptr", this.hwnd, "Ptr", 0, "Int", true, "Int")
            }
        }
        DllCall("RemovePropW", "Ptr", this.hwnd, "Str", TaskbarClickThrough.regionProperty, "Ptr")
        this.applied := 0
    }
}

class TaskbarRegion {
    __New(l := 0, t := 0, r := 0, b := 0) {
        this.handle := DllCall("gdi32\CreateRectRgn", "Int", l, "Int", t, "Int", r, "Int", b, "Ptr")
        if !this.handle
            throw OSError()
    }

    __Delete() {
        if this.handle
            DllCall("gdi32\DeleteObject", "Ptr", this.handle)
    }

    Add(l, t, r, b) {
        part := TaskbarRegion(l, t, r, b)
        if !DllCall("gdi32\CombineRgn", "Ptr", this.handle, "Ptr", this.handle, "Ptr", part.handle, "Int", 2)
            throw OSError()
    }

    Read(hwnd) => DllCall("GetWindowRgn", "Ptr", hwnd, "Ptr", this.handle, "Int") != 0

    Equals(other) => DllCall("gdi32\EqualRgn", "Ptr", this.handle, "Ptr", other.handle, "Int") != 0

    Fingerprint() {
        size := DllCall("gdi32\GetRegionData", "Ptr", this.handle, "UInt", 0, "Ptr", 0, "UInt")
        if !size
            throw OSError()
        data := Buffer(size)
        if DllCall("gdi32\GetRegionData", "Ptr", this.handle, "UInt", size, "Ptr", data, "UInt") != size
            throw OSError()

        ; RGNDATA contains a 32-byte header followed by 16-byte RECTs.
        ; Hash words instead of bytes to keep the ownership check inexpensive.
        hash := 2166136261
        Loop size // 4
            hash := ((hash ^ NumGet(data, (A_Index - 1) * 4, "UInt")) * 16777619) & 0xFFFFFFFF
        return hash ? hash : 1
    }

    Apply(hwnd) {
        ownedByWindow := TaskbarRegion()
        if !DllCall("gdi32\CombineRgn", "Ptr", ownedByWindow.handle, "Ptr", this.handle, "Ptr", 0, "Int", 5)
            throw OSError()
        if !DllCall("SetWindowRgn", "Ptr", hwnd, "Ptr", ownedByWindow.handle, "Int", true, "Int")
            return false
        ; Windows has taken ownership of the copy.
        ownedByWindow.handle := 0
        return true
    }
}
