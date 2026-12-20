import Foundation

/// 远程桌面工具栏上的扬声器按钮（手机与 Mac 主控端共用）：开关声音，并按那台 Mac 记住选择，下次看它时照样打开。
extension RemoteDesktopSession {
    /// 按钮显示为「开着」：正在打开或正在放。
    var isAudioOn: Bool {
        switch audioState {
        case .starting, .playing: return true
        case .off, .unavailable: return false
        }
    }

    /// 按钮点一下：翻转声音，记住这台 Mac 的选择。本机播放打不开时 `setAudio` 自己复位、不叫 Mac 开声音，
    /// 这里照样记成「要声音」——下次换个能放的输出设备还会自动打开，本次的原因由 `audioState` 交给界面提示。
    func toggleAudio(defaults: UserDefaults = RemoteLocalState.defaults) {
        // 老 Mac 不报 `desktop-audio` 时按钮不显示；万一被调到也别记下一个那台 Mac 给不了的选择。
        guard supportsAudio else { return }
        let on = !isAudioOn
        setAudio(on)
        if let mac = client.macDeviceID { RemoteDesktopAudioPreference.setWantsAudio(on, mac: mac, defaults: defaults) }
    }

    /// 开流成功后：上次看这台 Mac 时开着声音就照样打开。
    func restoreAudioIfWanted(defaults: UserDefaults = RemoteLocalState.defaults) {
        guard supportsAudio, audioState == .off, let mac = client.macDeviceID,
              RemoteDesktopAudioPreference.wantsAudio(mac: mac, defaults: defaults) else { return }
        setAudio(true)
    }}

extension RemoteDesktopSession {
    // MARK: - 声音

    /// 打开 / 关闭声音（远程桌面工具栏上的扬声器按钮，见 `toggleAudio`）。
    func setAudio(_ on: Bool) {
        guard supportsAudio else { return }
        wantsAudio = on
        if on {
            audioState = .starting
            startAudioPlayback()
        } else {
            audioState = .off
            stopAudioPlayback()
        }
        // 本机播放没能打开时 `startAudioPlayback` 已把 `wantsAudio` 复位：这时不能再叫 Mac 开声音，
        // 不然 Mac 一路采集、编码、发送，手机这头没人放。
        requestAudio(wantsAudio)
    }

    func requestAudio(_ on: Bool) {
        guard let attachment else { return }
        let request = RemoteDesktopAudioRequest(
            enabled: on, codecs: RemoteDesktopAudioRequest.codecs(lossless: client.supportsDesktopAudioLossless),
            windowAppOnly: audioFollowsWindowApp ? true : nil)
        attachment.link.send(RemoteMessage(.desktopAudio, channel: attachment.channel, payload: RemoteJSON.encode(request)))
    }

    func audioFormatArrived(_ format: RemoteDesktopAudioFormat, generation arrived: Int) {
        guard arrived == generation, !isStopped else { return }
        guard wantsAudio else {
            // 手机已经不要声音了，Mac 却开起了一条（开关交错到达）：叫它停下，免得白白采集、发送。
            if format.codec != nil { requestAudio(false) }
            return
        }
        if format.codec == nil {
            wantsAudio = false
            stopAudioPlayback()
            audioState = .unavailable(format.message ?? String(localized: "Mac 没有传来声音"))
        } else {
            audioState = .playing
        }
    }

    private func startAudioPlayback() {
        guard !audioPlaying, let audioOutput else { return }
        let receiver = audioReceiver
        audioOutput.onInterrupted = { [weak self] reason in self?.audioInterrupted(reason) }
        let clock = ContinuousClock()
        let started = clock.now
        // 开屏时间线还开着（首帧还没上屏）就记下开声音占了主线程多久：这段时间「正在连接」那层撤不掉。
        // 播放引擎在自己的队列上启动（`RemoteAudioEnginePlayer`），这里应当只有几毫秒。
        defer {
            openTrace?.event(String(localized: "开声音占主线程 \(RemoteConnectTrace.millis(clock.now - started)) ms"))
        }
        do {
            try audioOutput.start(pull: { receiver.pull(into: $0, frames: $1) })
            audioPlaying = true
        } catch {
            #if os(macOS)
            audioState = .unavailable(String(localized: "这台 Mac 上无法播放声音：\(error.localizedDescription)"))
            #else
            audioState = .unavailable(String(localized: "手机上无法播放声音：\(error.localizedDescription)"))
            #endif
            wantsAudio = false
        }
    }

    func stopAudioPlayback() {
        guard audioPlaying else { return }
        audioPlaying = false
        audioOutput?.stop()
    }

    private func audioInterrupted(_ reason: String) {
        guard wantsAudio else { return }
        setAudio(false)
        audioState = .unavailable(reason)
    }
}
