//
//  VideoPaperApp.swift
//  VideoPaper
//

import SwiftUI

@main
struct VideoPaperApp: App {
    private let isRunningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    var body: some Scene {
        WindowGroup {
            if isRunningTests {
                Color.clear
                    .frame(width: 1, height: 1)
            } else {
                ContentView()
            }
        }
        .defaultSize(width: 860, height: 560)
    }
}
