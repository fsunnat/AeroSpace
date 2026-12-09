import AppKit
import Common

/// PIDs of apps that AeroSpace itself hid (AX `kAXHiddenAttribute`, same as cmd-h) because all their windows are on invisible
/// workspaces. Windows that are only moved into the corner are still "visible" for macOS, so apps keep rendering them
/// and WindowServer keeps compositing them. A hidden app gets `occlusionState = hidden` and stops drawing.
///
/// Apps from this set are not treated as "macOS hidden apps" (their windows stay on their workspaces)
@MainActor private(set) var appsHiddenByAeroSpace: Set<pid_t> = []

@MainActor
func isAppHiddenByAeroSpace(_ pid: pid_t) -> Bool { appsHiddenByAeroSpace.contains(pid) }

/// The app was unhidden from outside (cmd-tab, Dock, etc.) or terminated. Forget about it
@MainActor
func forgetAppHiddenByAeroSpace(_ pid: pid_t) {
    appsHiddenByAeroSpace.remove(pid)
}

/// Computed once per layout pass: apps that may be hidden right now
@MainActor
func appsToHideOnInvisibleWorkspaces() -> Set<pid_t> {
    if !config.hideAppsOnInvisibleWorkspaces || !TrayMenuModel.shared.isEnabled { return [] }
    let frontmostPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
    var hasOffscreenWindow: Set<pid_t> = []
    var blocked: Set<pid_t> = []
    for window in MacWindow.allWindows {
        let pid = window.macApp.pid
        if window.lifeStatus != .alive { continue } // Neutral: closed windows, windows on other macOS Spaces
        switch window.windowParentCases {
            case .tilingContainer, .floatingWindowsContainer:
                if let workspace = window.nodeWorkspace, !workspace.isVisible {
                    hasOffscreenWindow.insert(pid)
                } else {
                    blocked.insert(pid)
                }
            case .macosMinimizedWindowsContainer, .macosHiddenAppsWindowsContainer:
                continue // Neutral: these windows aren't rendered anyway
            case .macosFullscreenWindowsContainer, .macosPopupWindowsContainer, nil:
                blocked.insert(pid) // Be conservative: hiding the app would hide these windows too
        }
    }
    var result: Set<pid_t> = []
    for pid in hasOffscreenWindow.subtracting(blocked) {
        guard let app = MacApp.allAppsMap[pid] else { continue }
        let nsApp = app.nsApp
        if pid == frontmostPid || nsApp.isActive { continue } // The user is switching to it right now (cmd-tab, Dock)
        if nsApp.activationPolicy != .regular { continue }
        if pid == myPid { continue }
        if let bundleId = nsApp.bundleIdentifier, config.hideAppsOnInvisibleWorkspacesExclude.contains(bundleId) { continue }
        result.insert(pid)
    }
    return result
}

/// Step 1, before visible workspaces are laid out: unhide apps that got a window on a visible workspace
///
/// Hiding and unhiding go through AX: NSRunningApplication.unhide() of another app is a silent no-op on recent macOS.
/// AX calls are asynchronous, so `isHidden` isn't checked here: our own hiding may still be in flight
@MainActor
func unhideAppsHiddenByAeroSpace(except stillHidden: Set<pid_t>, forTermination: Bool = false) {
    for pid in appsHiddenByAeroSpace where !stillHidden.contains(pid) {
        appsHiddenByAeroSpace.remove(pid)
        guard let app = MacApp.allAppsMap[pid], !app.nsApp.isTerminated else { continue }
        if forTermination {
            app.setAxHiddenForTermination(false)
        } else {
            app.setAxHidden(false)
        }
    }
}

/// Step 2, after invisible workspaces are moved into the corner: hide apps that have nothing to show
@MainActor
func hideAppsOnInvisibleWorkspaces(_ toHide: Set<pid_t>) {
    for pid in toHide where !appsHiddenByAeroSpace.contains(pid) {
        guard let app = MacApp.allAppsMap[pid] else { continue }
        // Hidden by the user (cmd-h): not ours, don't take ownership, otherwise we would unhide it later
        if app.nsApp.isHidden { continue }
        // Insert before hiding because didHideApplicationNotification must already see the app as ours
        appsHiddenByAeroSpace.insert(pid)
        app.setAxHidden(true)
    }
}

/// On AeroSpace disable: give everything back
@MainActor
func unhideAllAppsHiddenByAeroSpace() {
    unhideAppsHiddenByAeroSpace(except: [])
}

/// On AeroSpace quit: give everything back and wait for it, the process is about to exit
@MainActor
func unhideAllAppsHiddenByAeroSpaceForTermination() {
    unhideAppsHiddenByAeroSpace(except: [], forTermination: true)
}
