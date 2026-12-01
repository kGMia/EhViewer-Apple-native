//
//  ReaderSettingsSheet.swift
//  ehviewer apple
//
//  阅读器设置面板
//

import SwiftUI
import EhModels
import EhSettings
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - Reader Settings Sheet

struct ReaderSettingsSheet: View {
    @Binding var readingDirection: ReadingDirection
    @Binding var scaleMode: ScaleMode
    @Binding var startPosition: StartPosition
    @Binding var autoPageEnabled: Bool
    @Binding var showClock: Bool
    @Binding var showProgress: Bool
    @Binding var showBattery: Bool
    @Binding var showPageInterval: Bool
    @Binding var pageDisplayMode: ReaderPageDisplayMode
    @Binding var pageAnimationEnabled: Bool
    @Binding var backgroundMode: ReaderBackgroundMode
    let showsPageLayoutSettings: Bool
    #if os(macOS)
    @Binding var isFullScreen: Bool
    let onToggleFullscreen: () -> Void
    #endif
    @State private var keepScreenOn = AppSettings.shared.keepScreenOn
    @State private var autoPageInterval = AppSettings.shared.autoPageInterval
    @State private var draftShowClock = false
    @State private var draftShowProgress = false
    @State private var draftShowBattery = false
    @State private var draftShowPageInterval = false
    @State private var draftPageAnimation = true
    @State private var draftFullscreen = false
    @State private var hasLoadedDrafts = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("阅读方向") {
                    Picker("方向", selection: $readingDirection) {
                        ForEach(ReadingDirection.allCases, id: \.rawValue) { dir in
                            Label(dir.label, systemImage: dir.icon).tag(dir)
                        }
                    }
                    .onChange(of: readingDirection) { _, newValue in
                        AppSettings.shared.readingDirection = newValue.rawValue
                    }
                }

                Section("缩放模式") {
                    Picker("缩放", selection: $scaleMode) {
                        ForEach(ScaleMode.allCases, id: \.rawValue) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .onChange(of: scaleMode) { _, newValue in
                        AppSettings.shared.pageScaling = newValue.rawValue
                    }
                }

                Section("背景") {
                    Picker("阅读背景", selection: $backgroundMode) {
                        ForEach(ReaderBackgroundMode.allCases, id: \.rawValue) { mode in
                            Label(mode.label, systemImage: mode.icon).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: backgroundMode) { _, newValue in
                        AppSettings.shared.readerBackgroundMode = newValue.rawValue
                    }
                }

                Section("起始位置") {
                    Picker("位置", selection: $startPosition) {
                        ForEach(StartPosition.allCases, id: \.rawValue) { pos in
                            Text(pos.label).tag(pos)
                        }
                    }
                    .onChange(of: startPosition) { _, newValue in
                        AppSettings.shared.startPosition = newValue.rawValue
                    }
                }

                if showsPageLayoutSettings && readingDirection != .topToBottom {
                    Section("页面布局") {
                        Picker("显示方式", selection: $pageDisplayMode) {
                            ForEach(ReaderPageDisplayMode.allCases, id: \.rawValue) { mode in
                                Text(mode.label).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)

                        Toggle("翻页动画", isOn: $draftPageAnimation)
                            .onChange(of: draftPageAnimation) { _, value in
                                guard hasLoadedDrafts else { return }
                                pageAnimationEnabled = value
                            }
                    }
                }

                Section("显示") {
                    #if os(iOS)
                    Toggle("显示系统状态栏", isOn: Binding(
                        get: { draftShowClock || draftShowBattery },
                        set: { value in
                            draftShowClock = value
                            draftShowBattery = value
                            guard hasLoadedDrafts else { return }
                            showClock = value
                            showBattery = value
                            AppSettings.shared.showClock = value
                            AppSettings.shared.showBattery = value
                        }
                    ))
                    #else
                    Toggle("显示时钟", isOn: $draftShowClock)
                        .onChange(of: draftShowClock) { _, value in
                            guard hasLoadedDrafts else { return }
                            showClock = value
                            AppSettings.shared.showClock = value
                        }
                    #endif
                    Toggle("显示进度", isOn: $draftShowProgress)
                        .onChange(of: draftShowProgress) { _, value in
                            guard hasLoadedDrafts else { return }
                            showProgress = value
                            AppSettings.shared.showProgress = value
                        }
                    Toggle("页面间距", isOn: $draftShowPageInterval)
                        .onChange(of: draftShowPageInterval) { _, value in
                            guard hasLoadedDrafts else { return }
                            showPageInterval = value
                            AppSettings.shared.showPageInterval = value
                        }
                }

                Section("行为") {
                    #if os(macOS)
                    Toggle("全屏模式", isOn: $draftFullscreen)
                        .onChange(of: draftFullscreen) { _, desiredState in
                            guard hasLoadedDrafts, desiredState != isFullScreen else { return }
                            isFullScreen = desiredState
                            AppSettings.shared.readingFullscreen = desiredState
                            onToggleFullscreen()
                        }
                    #else
                    Toggle("屏幕常亮", isOn: $keepScreenOn)
                        .onChange(of: keepScreenOn) { _, value in
                            AppSettings.shared.keepScreenOn = value
                            UIApplication.shared.isIdleTimerDisabled = value
                        }
                    Toggle("全屏模式", isOn: Binding(
                        get: { AppSettings.shared.readingFullscreen },
                        set: { AppSettings.shared.readingFullscreen = $0 }
                    ))
                    #endif

                    #if os(iOS)
                    Toggle("自定义亮度", isOn: Binding(
                        get: { AppSettings.shared.customScreenLightness },
                        set: { AppSettings.shared.customScreenLightness = $0 }
                    ))

                    if AppSettings.shared.customScreenLightness {
                        HStack {
                            Image(systemName: "sun.min")
                            Slider(value: Binding(
                                get: { Double(AppSettings.shared.screenLightness) },
                                set: {
                                    AppSettings.shared.screenLightness = Int($0)
                                    setScreenBrightness(CGFloat($0) / 100.0)
                                }
                            ), in: 0...100)
                            Image(systemName: "sun.max")
                        }
                    }
                    #endif
                }

                Section("自动翻页") {
                    Stepper(
                        "间隔: \(autoPageInterval) 秒",
                        value: $autoPageInterval,
                        in: 1...60
                    )
                    .onChange(of: autoPageInterval) { _, value in
                        AppSettings.shared.autoPageInterval = value
                    }
                }
            }
            #if os(macOS)
            .toggleStyle(.switch)
            .formStyle(.grouped)
            #endif
            .navigationTitle("阅读设置")
            .onAppear {
                draftShowClock = showClock
                draftShowProgress = showProgress
                draftShowBattery = showBattery
                draftShowPageInterval = showPageInterval
                draftPageAnimation = pageAnimationEnabled
                #if os(macOS)
                draftFullscreen = isFullScreen
                #else
                draftFullscreen = AppSettings.shared.readingFullscreen
                #endif
                hasLoadedDrafts = true
            }
            #if os(macOS)
            .onChange(of: isFullScreen) { _, value in
                if draftFullscreen != value { draftFullscreen = value }
            }
            #endif
            .centeredSecondaryNavigationTitle()
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .buttonStyle(.glassProminent)
                }
            }
        }
        #if os(iOS)
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        #endif
    }
}

