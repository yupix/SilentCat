import AVFoundation
import AppKit
import CoreAudio

/// マイクと参照（スピーカーから出ている音）を受け、処理した音をドライバーの隠しデバイスへ書く。
/// 実在の出力デバイスへは何も出さない。HAL のオブジェクトの作成と破棄は control キューだけで行う。
final class Engine: ObservableObject {
    enum Status: Equatable { case idle, running, noDriver, noMicPermission, noMic, rateMismatch, failed }

    static let micUID = "app.silentcat.mic"
    static let bridgeUID = "app.silentcat.bridge"
    // shortcut: 鳴らし直すアプリは名指し。ほかにも見つかったらここへ足す
    static let replayerBundleIDs = ["com.finetuneapp.FineTune"]
    static let rate = 48000.0

    @Published private(set) var status: Status = .idle
    /// 偽にすると未処理のマイクを通す（聞き比べ用）。
    @Published var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "enabled")
            sc_flag_store(bypass, enabled ? 0 : 1)
        }
    }
    @Published var noiseSuppression: Bool {
        didSet {
            UserDefaults.standard.set(noiseSuppression, forKey: "noiseSuppression")
            let value = noiseSuppression
            control.async {
                self.ns = value
                self.evaluate()
            }
        }
    }

    /// 経路を決める材料。変わったときだけ作り直す（自分が作った集約デバイスの通知で回り続けない）。
    private struct Inputs: Equatable {
        var bridge, virtualMic, mic, output: AudioObjectID?
        var reading = false, authorized = false, ns = false
        var micRate: Double?
        var micStreams = 0
        var outputUID: String?
        var outputRate: Double?
        var replayers: [AudioObjectID] = []
    }

    private let control = DispatchQueue(label: "app.silentcat.control")
    // IO スレッドが読む。UI スレッドは値を書くだけ（sc_flag_store / sc_flag_load で受け渡す）
    private let bypass = UnsafeMutablePointer<Int32>.allocate(capacity: 1)

    // ここから下は control の上でだけ触る
    private var ns: Bool
    private var last: Inputs?
    private var pending: DispatchWorkItem?
    private var forceNext = false
    private var retry: DispatchWorkItem?
    private var sleeping = false // スリープの前に止めてから復帰するまで。この間は作らない
    private var sleepTimeout: DispatchWorkItem?
    // 自分が作った集約デバイスと tap の UID。壊す前に、番号がまだ自分のものかを確かめるのに使う
    private var aggregateUID: String?
    private var tapUID: String?
    private var watches: [() -> Void] = []
    private var virtualMicWatch: (id: AudioObjectID, remove: () -> Void)?
    private var micWatch: (id: AudioObjectID, remove: () -> Void)?
    private var outputWatch: (id: AudioObjectID, remove: () -> Void)?
    private var wakeObserver: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?
    private var filterURL: URL? // 覚えたフィルターの置き場所（スピーカーとマイクの組ごと）

    private var dsp: OpaquePointer?
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var aggregate = AudioObjectID(kAudioObjectUnknown)
    private var bridge = AudioObjectID(kAudioObjectUnknown)
    private var captureProc: AudioDeviceIOProcID?
    private var renderProc: AudioDeviceIOProcID?

    init() {
        UserDefaults.standard.register(defaults: ["enabled": true, "noiseSuppression": true])
        enabled = UserDefaults.standard.bool(forKey: "enabled")
        noiseSuppression = UserDefaults.standard.bool(forKey: "noiseSuppression")
        ns = UserDefaults.standard.bool(forKey: "noiseSuppression")
        bypass.initialize(to: UserDefaults.standard.bool(forKey: "enabled") ? 0 : 1)

        control.async {
            for selector in [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDefaultOutputDevice,
                             kAudioHardwarePropertyDevices, kAudioHardwarePropertyProcessObjectList] {
                self.watches.append(HAL.listen(HAL.system, selector, on: self.control) { self.schedule() })
            }
            // coreaudiod が再起動すると、tap・集約デバイス・デバイスごとのリスナーは全部無効になる。
            // デバイスの番号が前と同じでも、リスナーを付け直して作り直す
            self.watches.append(HAL.listen(HAL.system, kAudioHardwarePropertyServiceRestarted, on: self.control) {
                self.virtualMicWatch = nil
                self.micWatch = nil
                self.outputWatch = nil
                self.schedule(force: true)
            })
            self.evaluate()
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: nil
        ) { [weak self] _ in self?.control.async { self?.wake() } }
        // スリープの前に止めて、覚えたフィルターを書く（復帰の通知で作り直す）
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: nil
        ) { [weak self] _ in self?.control.sync { self?.sleep() } }
        // 初回はここで確認画面が出る。答えが出たら作り直す
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in self?.refresh() }
    }

    func shutdown() {
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        if let sleepObserver { NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver) }
        control.sync {
            pending?.cancel()
            retry?.cancel()
            sleepTimeout?.cancel()
            teardown()
            (watches + [virtualMicWatch?.remove, micWatch?.remove, outputWatch?.remove].compactMap { $0 }).forEach { $0() }
            watches = []
            virtualMicWatch = nil
            micWatch = nil
            outputWatch = nil
        }
    }

    /// スリープの前に止める。止めた後に届く HAL の通知・予約済みの処理・試し直しでは作り直さない（evaluate の入口で見る）。
    private func sleep() {
        sleeping = true
        pending?.cancel()
        retry?.cancel()
        retry = nil
        teardown()
        // 復帰の通知が来なかったときに止まったままにしない。この時計はスリープ中は進まないので、起きている時間で 60 秒。
        // スリープの通知の後は、遅くとも 30 秒ほどでスリープに入る。起きたまま 60 秒たったなら、もうスリープの途中ではない
        sleepTimeout?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.wake() }
        sleepTimeout = item
        control.asyncAfter(deadline: .now() + 60, execute: item)
    }

    /// 復帰で 1 回だけ作り直す。
    private func wake() {
        sleeping = false
        sleepTimeout?.cancel()
        sleepTimeout = nil
        schedule(force: true)
    }

    /// 材料が同じでも作り直す（権限の変化）。
    private func refresh() {
        control.async { self.schedule(force: true) }
    }

    /// 通知を 300 ms まとめてから作り直す。
    private func schedule(force: Bool = false) {
        forceNext = forceNext || force
        pending?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let force = self.forceNext
            self.forceNext = false
            self.evaluate(force: force)
        }
        pending = item
        control.asyncAfter(deadline: .now() + 0.3, execute: item)
    }

    private func readInputs() -> Inputs {
        var i = Inputs()
        i.bridge = HAL.device(uid: Self.bridgeUID)
        i.virtualMic = HAL.device(uid: Self.micUID)
        i.reading = i.virtualMic.map(HAL.isRunningSomewhere) ?? false
        i.authorized = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        i.ns = ns
        // 自分の仮想マイクと隠しデバイスはマイクにしない。既定の入力がそれなら内蔵マイクを使う
        let own = [i.bridge, i.virtualMic]
        let candidate = HAL.defaultDevice(input: true).flatMap { own.contains($0) || HAL.streamCount($0, input: true) == 0 ? nil : $0 }
        i.mic = candidate ?? HAL.builtInInput()
        i.micRate = i.mic.flatMap(HAL.sampleRate)
        i.micStreams = i.mic.map { HAL.streamCount($0, input: true) } ?? 0
        i.output = HAL.defaultDevice(input: false)
        i.outputUID = i.output.flatMap(HAL.uid)
        i.outputRate = i.output.flatMap(HAL.sampleRate)
        i.replayers = Self.replayerBundleIDs.flatMap(HAL.processObjects)
        return i
    }

    private func evaluate(force: Bool = false) {
        if sleeping { return }
        let want = readInputs()
        watch(&virtualMicWatch, want.virtualMic, kAudioDevicePropertyDeviceIsRunningSomewhere)
        watch(&micWatch, want.mic, kAudioDevicePropertyNominalSampleRate)
        watch(&outputWatch, want.output, kAudioDevicePropertyNominalSampleRate)
        // 材料が同じなら何もしない（自分が作って壊した集約デバイスの通知で回り続けない）
        if !force, want == last { return }
        last = want
        retry?.cancel()
        retry = nil
        teardown()
        let status = build(want)
        if status != .running { teardown() } // 途中まで作ったものを壊す。何も書かないので仮想マイクは無音
        DispatchQueue.main.async { self.status = status }
        // 作れなかった・権限が無いときは、2 秒おきに試し直す。どちらの状態も読み手がいるときにしか返らないので、
        // 読み手がいなくなる（材料が変わる）か、作れるか、終了するかで止まる。通知ではなく時間で試すので、自分の通知では回らない
        if status == .failed || status == .noMicPermission {
            let item = DispatchWorkItem { [weak self] in self?.evaluate(force: true) }
            retry = item
            control.asyncAfter(deadline: .now() + 2, execute: item)
        }
    }

    private func watch(_ slot: inout (id: AudioObjectID, remove: () -> Void)?, _ id: AudioObjectID?,
                       _ selector: AudioObjectPropertySelector) {
        if slot?.id == id { return }
        slot?.remove()
        slot = id.map { ($0, HAL.listen($0, selector, on: control) { [weak self] in self?.schedule() }) }
    }

    private func build(_ want: Inputs) -> Status {
        guard let bridge = want.bridge, want.virtualMic != nil else { return .noDriver }
        guard want.reading else { return .idle } // 読み手がいない間はマイクを使わない
        guard let mic = want.mic, want.micStreams > 0 else { return .noMic }
        guard want.authorized else { return .noMicPermission }
        guard let outputUID = want.outputUID, let micUID = HAL.uid(mic) else { return .failed }
        // shortcut: マイクが 48 kHz でないときは動かさず、状態に出す（内蔵マイクは 48 kHz）。AirPods のマイクなどで要るなら capture 側に変換を足す
        guard want.micRate == Self.rate else { return .rateMismatch }

        // 参照はスピーカーから出る音を 1 回だけ含む: 鳴らし直すアプリがいればその出力だけ、いなければ自分以外の全部
        let description: CATapDescription
        if !want.replayers.isEmpty {
            description = CATapDescription(processes: want.replayers, deviceUID: outputUID, stream: 0)
        } else {
            guard let me = HAL.processObject() else { return .failed }
            description = CATapDescription(excludingProcesses: [me], deviceUID: outputUID, stream: 0)
        }
        description.name = "SilentCat Reference"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        tapUID = description.uuid.uuidString
        guard AudioHardwareCreateProcessTap(description, &tap) == noErr else { return .failed }

        // マイクの時計を主にし、参照は drift 補正でそろえる。出力のサブデバイスは持たない
        let uid = "app.silentcat.capture." + UUID().uuidString
        aggregateUID = uid
        let settings: [String: Any] = [
            kAudioAggregateDeviceNameKey: "SilentCat Capture",
            kAudioAggregateDeviceUIDKey: uid,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceMainSubDeviceKey: micUID,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: micUID]],
            kAudioAggregateDeviceTapListKey: [
                [kAudioSubTapUIDKey: description.uuid.uuidString, kAudioSubTapDriftCompensationKey: true],
            ],
        ]
        guard AudioHardwareCreateAggregateDevice(settings as CFDictionary, &aggregate) == noErr else { return .failed }
        // 入力のバッファーは、マイクのストリームが先、参照が後。作った直後はストリームがそろっていないことがある
        let tapIndex = want.micStreams
        for _ in 0..<10 where HAL.streamCount(aggregate, input: true) != tapIndex + 1 { usleep(100_000) }
        guard HAL.streamCount(aggregate, input: true) == tapIndex + 1, HAL.sampleRate(aggregate) == Self.rate else { return .failed }

        guard let dsp = sc_dsp_create(Int32(Self.rate), want.ns ? 1 : 0) else { return .failed }
        self.dsp = dsp
        // 覚えたフィルターを読む（IO を始める前）。書くのは teardown
        filterURL = FilterStore.directory.map { FilterStore.url(output: outputUID, mic: micUID, in: $0) }
        if let filterURL { FilterStore.load(dsp, from: filterURL) }
        self.bridge = bridge
        let bypass = self.bypass

        // IO スレッド: 開始時に受け取った dsp と bypass にだけ触る
        var status = AudioDeviceCreateIOProcIDWithBlock(&captureProc, aggregate, nil) { _, input, _, _, _ in
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            guard buffers.count > tapIndex else { return }
            let m = buffers[0], r = buffers[tapIndex]
            guard let mic = m.mData, let ref = r.mData, m.mNumberChannels > 0, r.mNumberChannels > 0 else { return }
            let frames = m.mDataByteSize / 4 / m.mNumberChannels
            guard r.mDataByteSize / 4 / r.mNumberChannels == frames else { return } // 参照が無いなら積まない（無音）
            sc_dsp_capture(dsp, mic.assumingMemoryBound(to: Float.self), Int32(m.mNumberChannels),
                           ref.assumingMemoryBound(to: Float.self), Int32(r.mNumberChannels), Int32(frames), sc_flag_load(bypass))
        }
        guard status == noErr else { return .failed }
        // 隠しデバイスへ書く間隔を 512 フレームに決める（1024 だと、リングにためる 20 ms では足りない回が出て、無音が挟まる）
        var size: UInt32 = 512
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyBufferFrameSize, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        AudioObjectSetPropertyData(bridge, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &size)
        status = AudioDeviceCreateIOProcIDWithBlock(&renderProc, bridge, nil) { _, _, _, output, _ in
            let buffers = UnsafeMutableAudioBufferListPointer(output)
            guard buffers.count > 0, let out = buffers[0].mData, buffers[0].mNumberChannels > 0 else { return }
            let channels = buffers[0].mNumberChannels
            _ = sc_dsp_render(dsp, out.assumingMemoryBound(to: Float.self), Int32(channels),
                              Int32(buffers[0].mDataByteSize / 4 / channels))
        }
        guard status == noErr, AudioDeviceStart(bridge, renderProc) == noErr,
              AudioDeviceStart(aggregate, captureProc) == noErr else { return .failed }
        return .running
    }

    /// 順序を守る: 両 IOProc を止める → IOProc → 集約デバイス → 参照 tap → dsp。
    private func teardown() {
        if let captureProc { AudioDeviceStop(aggregate, captureProc) }
        if let renderProc { AudioDeviceStop(bridge, renderProc) }
        if let captureProc { AudioDeviceDestroyIOProcID(aggregate, captureProc) }
        if let renderProc { AudioDeviceDestroyIOProcID(bridge, renderProc) }
        captureProc = nil
        renderProc = nil
        // 番号で壊す前に、その番号がまだ自分の作ったものかを HAL に聞く。coreaudiod の再起動より前の番号は、
        // 無効か、ほかのデバイスに振り直されているので UID が合わない。再起動の通知が作り直しの前後どちらに届いても同じ
        if aggregate != kAudioObjectUnknown, let aggregateUID, HAL.uid(aggregate) == aggregateUID {
            AudioHardwareDestroyAggregateDevice(aggregate)
        }
        aggregate = AudioObjectID(kAudioObjectUnknown)
        // tap の UID は大文字・小文字の書き方が決まっていないので、区別せずに比べる
        if tap != kAudioObjectUnknown, let tapUID, HAL.tapUID(tap)?.caseInsensitiveCompare(tapUID) == .orderedSame {
            AudioHardwareDestroyProcessTap(tap)
        }
        tap = AudioObjectID(kAudioObjectUnknown)
        if let dsp {
            if let filterURL { FilterStore.save(dsp, to: filterURL) } // IO は止まっている
            sc_dsp_destroy(dsp)
        }
        dsp = nil
    }
}
