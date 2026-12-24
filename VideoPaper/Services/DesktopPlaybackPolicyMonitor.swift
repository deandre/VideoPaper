//
//  DesktopPlaybackPolicyMonitor.swift
//  VideoPaper
//

import Foundation
import AppKit
import IOKit.ps

@MainActor
final class DesktopPlaybackPolicyMonitor {
    private(set) var conditions = SystemPlaybackConditions()

    private var onChange: ((SystemPlaybackConditions) -> Void)?
    private var distributedTokens: [NSObjectProtocol] = []
    private var workspaceTokens: [NSObjectProtocol] = []
    private var defaultCenterTokens: [NSObjectProtocol] = []
    private var powerRunLoopSource: CFRunLoopSource?
    private var isRunning = false

    func start(onChange: @escaping (SystemPlaybackConditions) -> Void) {
        guard !isRunning else { return }
        isRunning = true
        self.onChange = onChange

        conditions.isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        conditions.isOnBattery = Self.readIsOnBatteryPower()
        conditions.isScreenLocked = false
        conditions.isSystemSleeping = false

        let distCenter = DistributedNotificationCenter.default()
        distributedTokens.append(
            distCenter.addObserver(forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.update { $0.isScreenLocked = true }
                }
            }
        )
        distributedTokens.append(
            distCenter.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.update { $0.isScreenLocked = false }
                }
            }
        )

        let wsCenter = NSWorkspace.shared.notificationCenter
        workspaceTokens.append(
            wsCenter.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.update { $0.isSystemSleeping = true }
                }
            }
        )
        workspaceTokens.append(
            wsCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.update { $0.isSystemSleeping = false }
                }
            }
        )
        workspaceTokens.append(
            wsCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.update { $0.isSystemSleeping = true }
                }
            }
        )
        workspaceTokens.append(
            wsCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.update { $0.isSystemSleeping = false }
                }
            }
        )
        workspaceTokens.append(
            wsCenter.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.update { $0.isScreenLocked = true }
                }
            }
        )
        workspaceTokens.append(
            wsCenter.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.update { $0.isScreenLocked = false }
                }
            }
        )

        defaultCenterTokens.append(
            NotificationCenter.default.addObserver(
                forName: Notification.Name.NSProcessInfoPowerStateDidChange,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
                Task { @MainActor [weak self] in
                    self?.update { $0.isLowPowerMode = lowPower }
                }
            }
        )

        startPowerSourceMonitor()
        onChange(conditions)
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        onChange = nil

        let distCenter = DistributedNotificationCenter.default()
        for token in distributedTokens { distCenter.removeObserver(token) }
        distributedTokens.removeAll()

        let wsCenter = NSWorkspace.shared.notificationCenter
        for token in workspaceTokens { wsCenter.removeObserver(token) }
        workspaceTokens.removeAll()

        for token in defaultCenterTokens { NotificationCenter.default.removeObserver(token) }
        defaultCenterTokens.removeAll()

        stopPowerSourceMonitor()
    }

    private func update(_ mutate: (inout SystemPlaybackConditions) -> Void) {
        var next = conditions
        mutate(&next)
        guard next != conditions else { return }
        conditions = next
        onChange?(next)
    }

    private func startPowerSourceMonitor() {
        let context = Unmanaged.passUnretained(self).toOpaque()
        let callback: IOPowerSourceCallbackType = { rawContext in
            guard let rawContext else { return }
            let monitor = Unmanaged<DesktopPlaybackPolicyMonitor>.fromOpaque(rawContext).takeUnretainedValue()
            let onBattery = DesktopPlaybackPolicyMonitor.readIsOnBatteryPower()
            Task { @MainActor [weak monitor] in
                monitor?.update { $0.isOnBattery = onBattery }
            }
        }

        if let unmanagedSource = IOPSNotificationCreateRunLoopSource(callback, context) {
            let source = unmanagedSource.takeRetainedValue()
            powerRunLoopSource = source
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        }
    }

    private func stopPowerSourceMonitor() {
        if let source = powerRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            CFRunLoopSourceInvalidate(source)
            powerRunLoopSource = nil
        }
    }

    /// Reads whether the Mac is currently running on battery power.
    /// Uses exact CoreFoundation ownership rules:
    /// - IOPSCopyPowerSourcesInfo -> Create/Copy -> takeRetainedValue()
    /// - IOPSGetProvidingPowerSourceType -> Get -> takeUnretainedValue()
    nonisolated static func readIsOnBatteryPower() -> Bool {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
            return false
        }
        guard let type = IOPSGetProvidingPowerSourceType(snapshot)?.takeUnretainedValue() as String? else {
            return false
        }
        return type == (kIOPMBatteryPowerKey as String)
    }
}
