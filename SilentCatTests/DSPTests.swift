import XCTest

/// sc_dsp_* だけを呼ぶ。信号はここで決定的に合成し、実デバイスは使わない。
final class DSPTests: XCTestCase {
    static let fs = 48000

    struct RNG { // 決定的な乱数（-1〜1）
        var state: UInt64 = 1
        mutating func next() -> Float {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Float(Int32(truncatingIfNeeded: state >> 32)) / Float(Int32.max)
        }
    }

    /// 音楽: うなりのあるのこぎり波の和音 + 雑音のドラム + 短い高音（広帯域で、時間で変わる）
    static func music(seconds: Double) -> [Float] {
        var rng = RNG()
        let roots = [110.0, 130.81, 98.0, 146.83]
        return (0..<Int(seconds * Double(fs))).map { i in
            let t = Double(i) / Double(fs)
            var v = 0.0
            for m in [1.0, 1.26, 1.5, 2.0, 3.0] {
                let f = roots[Int(t / 2) % 4] * m * (1 + 0.003 * sin(2 * .pi * 5 * t))
                v += (2 * (f * t).truncatingRemainder(dividingBy: 1) - 1) * 0.15
            }
            v += Double(rng.next()) * 0.5 * exp(-t.truncatingRemainder(dividingBy: 0.5) * 30)
            v += 0.2 * sin(2 * .pi * (880 + 440 * Double(Int(t * 4) % 5)) * t) * exp(-t.truncatingRemainder(dividingBy: 0.25) * 8)
            return Float(v)
        }
    }

    /// スピーカーからマイクまで: 45 ms の遅れ（実機の内蔵スピーカーと内蔵マイクで測った値）と、80 ms ほど続く短い残響
    static func echo(of x: [Float], seed: UInt64 = 7) -> [Float] {
        var rng = RNG(state: seed)
        var taps: [(Int, Float)] = [(0, 1), (40, 0.5), (130, -0.3)]
        for k in 1...24 { taps.append((k * 157 + Int(seed), rng.next() * 0.4 * exp(-Float(k) / 8))) }
        let delay = 45 * fs / 1000
        var y = [Float](repeating: 0, count: x.count)
        for (lag, gain) in taps {
            let d = delay + lag
            for i in d..<x.count { y[i] += gain * x[i - d] }
        }
        return y
    }

    /// 声の代わり: 高さがゆれる倍音列を 4 Hz で断続する。start 秒より前は無音
    static func voice(seconds: Double, start: Double) -> [Float] {
        var phase = 0.0
        return (0..<Int(seconds * Double(fs))).map { i in
            let t = Double(i) / Double(fs)
            phase += (140 + 20 * sin(2 * .pi * 0.7 * t)) / Double(fs)
            guard t >= start else { return 0 }
            let gate = min(1, max(0, 4 * sin(2 * .pi * 4 * t) + 1.5)) // 立ち上がりをなだらかに
            var v = 0.0
            for k in 1...25 { v += sin(2 * .pi * Double(k) * phase) / Double(k) }
            return Float(v * gate)
        }
    }

    static func power(_ x: [Float], _ from: Double, _ to: Double) -> Double {
        let r = Int(from * Double(fs))..<min(Int(to * Double(fs)), x.count)
        return r.reduce(0.0) { $0 + Double(x[$1]) * Double(x[$1]) } / Double(max(r.count, 1))
    }

    static func dB(_ p: Double) -> Double { 10 * log10(p + 1e-20) }

    static func scaled(_ x: [Float], dBFS: Double, _ from: Double, _ to: Double) -> [Float] {
        let g = Float(sqrt(pow(10, dBFS / 10) / power(x, from, to)))
        return x.map { $0 * g }
    }

    /// out の中の clean の成分の大きさ（dB）。遅れは 0〜50 ms の範囲で探す
    static func level(of clean: [Float], in out: [Float], _ from: Double, _ to: Double) -> Double {
        let a = Int(from * Double(fs)), b = Int(to * Double(fs))
        var energy = 0.0, best = 0.0
        for i in stride(from: a, to: b, by: 3) { energy += Double(clean[i]) * Double(clean[i]) }
        for lag in stride(from: 0, to: 2400, by: 2) {
            var c = 0.0
            for i in stride(from: a, to: b, by: 3) { c += Double(out[i + lag]) * Double(clean[i]) }
            best = max(best, abs(c))
        }
        return 20 * log10(best / energy + 1e-12)
    }

    /// 声のある 100 ms の窓ごとに、out の中の solo（声だけを同じ処理に通した出力）の成分の大きさ（dB）を返す。
    /// 平均では見えない「短い間だけ声がほぼ消える」を数えるため
    static func windowLevels(of solo: [Float], in out: [Float], _ from: Double, _ to: Double) -> [Double] {
        let w = fs / 10
        return stride(from: Int(from * Double(fs)), to: Int(to * Double(fs)) - w, by: w).compactMap { t in
            var energy = 0.0, c = 0.0
            for i in t..<(t + w) { energy += Double(solo[i]) * Double(solo[i]); c += Double(out[i]) * Double(solo[i]) }
            return dB(energy / Double(w)) < -45 ? nil : max(-40, 20 * log10(abs(c / energy) + 1e-9))
        }.sorted()
    }

    /// 収音側と出力側を chunk フレームずつ交互に呼び、出力をつなげて返す。ref は refChannels チャンネルのインターリーブ
    /// before は作った直後、after は壊す直前に呼ぶ（覚えたフィルターの読み込みと書き出し）
    func run(mic: [Float], ref: [Float], ns: Bool, bypass: Bool = false, chunk: Int = 480, refChannels: Int = 1,
             before: (OpaquePointer?) -> Void = { _ in }, after: (OpaquePointer?) -> Void = { _ in },
             each: (OpaquePointer?, Int) -> Void = { _, _ in }) -> [Float] { // each: 塊ごとに、そこまでに流したフレーム数
        let dsp = sc_dsp_create(Int32(Self.fs), ns ? 1 : 0)
        XCTAssertNotNil(dsp)
        before(dsp)
        defer { after(dsp); sc_dsp_destroy(dsp) }
        var out = [Float](repeating: -9, count: mic.count / chunk * chunk)
        for at in stride(from: 0, to: out.count, by: chunk) {
            mic.withUnsafeBufferPointer { m in
                ref.withUnsafeBufferPointer { r in
                    sc_dsp_capture(dsp, m.baseAddress! + at, 1, r.baseAddress! + at * refChannels, Int32(refChannels), Int32(chunk), bypass ? 1 : 0)
                }
            }
            out.withUnsafeMutableBufferPointer { o in _ = sc_dsp_render(dsp, o.baseAddress! + at, 1, Int32(chunk)) }
            each(dsp, at + chunk)
        }
        return out + [Float](repeating: 0, count: Self.fs) // 遅れを探すぶんの余白
    }

    static let reference = scaled(music(seconds: 10), dBFS: -20, 2, 8)
    static let echoOnly = scaled(echo(of: reference), dBFS: -16, 2, 8)
    static let speech = scaled(voice(seconds: 10, start: 5), dBFS: -26, 5, 10)

    // ステレオの音楽: 左右で中身が違い、左右のスピーカーからマイクまでの道も違う（右は少し遠い）
    // 左右の差は和より 2 dB 小さいだけ（実機で流した音楽で測った値）
    static let side = scaled(Array(music(seconds: 10).reversed()), dBFS: -22, 2, 8)
    static let left = zip(reference, side).map { $0 + $1 }
    static let right = zip(reference, side).map { $0 - $1 }
    static let stereoReference = zip(left, right).flatMap { [$0, $1] }
    static let stereoEcho = scaled(zip(echo(of: left), echo(of: right, seed: 11)).map { $0 + 0.7 * $1 }, dBFS: -16, 2, 8)

    /// 左右で違う音楽が消える（左右の平均の 1 本を参照にすると、左右の差の成分は引けない）。実測 33.6 dB。
    /// 合成のエコーは歪みが無いので、実機の値（線形で 15〜20 dB）より大きく出る。
    func testStereoMusicIsRemoved() {
        let out = run(mic: Self.stereoEcho, ref: Self.stereoReference, ns: false, refChannels: 2)
        let reduction = Self.dB(Self.power(Self.stereoEcho, 5, 10)) - Self.dB(Self.power(out, 5, 10))
        print("stereo echo reduction: \(reduction) dB")
        XCTAssertGreaterThan(reduction, 31)
    }

    func checkEchoRemoved(ns: Bool) {
        let out = run(mic: Self.echoOnly, ref: Self.reference, ns: ns)
        let reduction = Self.dB(Self.power(Self.echoOnly, 5, 10)) - Self.dB(Self.power(out, 5, 10))
        print("echo reduction ns=\(ns): \(reduction) dB")
        XCTAssertGreaterThan(reduction, ns ? 43 : 36) // 実測 45.6 / 38.8 dB
    }

    func checkBypass(ns: Bool) {
        let ramp = (0..<9600).map { Float($0 + 1) }
        let out = run(mic: ramp, ref: ramp, ns: ns, bypass: true)
        let first = out.firstIndex { $0 != 0 }!
        XCTAssertLessThanOrEqual(first, 1440) // 20 ms たまってから出し始める（256 フレーム単位で積むので、少し遅れる）
        XCTAssertEqual(Array(out[first..<9600]), Array(ramp[0..<(9600 - first)])) // 処理を通らない、そのままのマイク
    }

    func testEchoIsRemoved() { checkEchoRemoved(ns: false) }
    func testEchoIsRemovedWithNoiseSuppression() { checkEchoRemoved(ns: true) }
    func testBypassPassesMicThrough() { checkBypass(ns: false) }
    func testBypassPassesMicThroughWithNoiseSuppression() { checkBypass(ns: true) }

    /// ステレオの音楽が声より 10 dB 大きいダブルトークで、声が残る。平均ではなく 100 ms の窓ごとに見る
    /// （平均は残っていても、帯域ごと・短い間だけ声がほぼ消える失敗があるため）。
    /// 比べる相手は、声だけを同じ処理に通した出力（処理そのものの位相のずれを数えないため）。
    /// 実測: 中央 -1.1 dB、下位 10% -2.7 dB、-12 dB 未満の窓 0%、高域の下位 10% -1.8 dB。しきい値は 2〜3 dB の余裕。
    func testVoiceSurvivesDoubleTalk() {
        let silence = [Float](repeating: 0, count: Self.speech.count)
        let solo = run(mic: Self.speech, ref: silence, ns: false)
        let mic = zip(Self.stereoEcho, Self.speech).map { $0 + $1 }
        let processed = run(mic: mic, ref: Self.stereoReference, ns: false, refChannels: 2)
        let levels = Self.windowLevels(of: solo, in: processed, 6, 10)
        let median = levels[levels.count / 2], low = levels[levels.count / 10]
        let lost = Double(levels.filter { $0 < -12 }.count) / Double(levels.count)
        print("double-talk voice: median \(median) dB, p10 \(low) dB, lost \(lost), windows \(levels.count)")
        // 高域（差分で低域を落とす）。全体では低域が勝つので、声の高域だけ消える失敗（実機で起きた）はここで見る
        func high(_ x: [Float]) -> [Float] { zip(x.dropFirst(), x).map { 16 * ($0 - $1) } + [0] } // 16 倍: 窓を選ぶしきい値に届かせる
        let highLevels = Self.windowLevels(of: high(solo), in: high(processed), 6, 10)
        let highLow = highLevels[highLevels.count / 10]
        print("double-talk voice high band: median \(highLevels[highLevels.count / 2]) dB, p10 \(highLow) dB")
        XCTAssertGreaterThan(highLow, -4.5)
        XCTAssertGreaterThan(median, -3.5)
        XCTAssertGreaterThan(low, -5.5)
        XCTAssertLessThan(lost, 0.05)
    }

    func testRingBounds() {
        let dsp = sc_dsp_create(48000, 0)
        defer { sc_dsp_destroy(dsp) }
        var out = [Float](repeating: -9, count: 4800)
        XCTAssertEqual(sc_dsp_render(dsp, &out, 1, 4800), 0) // 何も積んでいない
        XCTAssertEqual(out, [Float](repeating: 0, count: 4800))

        // 100 ms を超えて積む（256 フレーム × 28 個 = 7168）→ 取れるのは最新の 20 ms
        let ramp = (0..<24000).map { Float($0 + 1) }
        sc_dsp_capture(dsp, ramp, 1, ramp, 1, 7200, 1)
        XCTAssertEqual(sc_dsp_render(dsp, &out, 1, 4800), 960)
        XCTAssertEqual(Array(out[0..<960]), Array(ramp[(7168 - 960)..<7168]))
        XCTAssertEqual(Array(out[960...]), [Float](repeating: 0, count: 4800 - 960))

        // 出力側が読まないままリングの容量（16384）を超えて積む → 未読の場所は上書きせず、入らない分を捨てる。
        // 入ったのは 256 フレーム × 64 個（前の端数 32 フレーム + 今回の先頭 16352 フレーム）で、取れるのはその最後の 20 ms
        sc_dsp_capture(dsp, ramp, 1, ramp, 1, 24000, 1)
        XCTAssertEqual(sc_dsp_render(dsp, &out, 1, 4800), 960)
        XCTAssertEqual(Array(out[0..<960]), Array(ramp[(16352 - 960)..<16352]))

        // ステレオの出力は全チャンネル同じ値。参照なし（NULL）でも落ちない
        let other = sc_dsp_create(48000, 1)
        defer { sc_dsp_destroy(other) }
        var stereo = [Float](repeating: -9, count: 2 * 960)
        sc_dsp_capture(other, ramp, 1, nil, 0, 1024, 1)
        XCTAssertEqual(sc_dsp_render(other, &stereo, 2, 960), 960)
        XCTAssertEqual(stereo[0], 1); XCTAssertEqual(stereo[1], 1); XCTAssertEqual(stereo[1919], 960)

        XCTAssertNil(sc_dsp_create(44100, 0)) // 定数は 48 kHz で決めてある
    }

    /// 256 フレームの倍数（512）でもそうでなくても（441）、順序と個数が合う
    func testOddChunkKeepsOrderAndCount() {
        for chunk in [512, 441] {
            let ramp = (0..<(chunk * 100)).map { Float($0 + 1) }
            let out = run(mic: ramp, ref: ramp, ns: false, bypass: true, chunk: chunk).prefix(ramp.count).filter { $0 != 0 }
            XCTAssertEqual(Array(out), Array(ramp[0..<out.count])) // 抜けも重なりもない
            XCTAssertGreaterThan(out.count, ramp.count - 2400)     // 残りは 256 フレームの端数とリングの中だけ
        }
    }

    static func exported(_ dsp: OpaquePointer?) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: Int(sc_dsp_state_size(dsp)))
        let n = sc_dsp_state_export(dsp, &bytes, Int32(bytes.count))
        return Array(bytes.prefix(Int(n)))
    }

    /// 覚えたフィルターを書いて読むと、始めてすぐの音楽の消え方が初回より良い。合わない・壊れた中身は使わず、何も変えない。
    /// 実測: 最初の 1 秒（0.2〜1.2 秒）の減衰は、初回 6.8 dB、覚えた後 54.4 dB。
    func testLearnedFilterRoundTrip() {
        var state: [UInt8] = []
        let cold = run(mic: Self.stereoEcho, ref: Self.stereoReference, ns: true, refChannels: 2, after: { state = Self.exported($0) })
        XCTAssertEqual(state.count, Int(sc_dsp_state_size(sc_dsp_create(48000, 1))))
        func early(_ out: [Float]) -> Double { Self.dB(Self.power(Self.stereoEcho, 0.2, 1.2)) - Self.dB(Self.power(out, 0.2, 1.2)) }
        var imported: Int32 = -1
        let warm = run(mic: Self.stereoEcho, ref: Self.stereoReference, ns: true, refChannels: 2,
                       before: { imported = sc_dsp_state_import($0, state, Int32(state.count)) })
        XCTAssertEqual(imported, 1)
        print("first second: cold \(early(cold)) dB, warm \(early(warm)) dB")
        XCTAssertGreaterThan(early(warm), early(cold) + 20)

        // 学習が足りない（参照が鳴っている時間が 10 秒に満たない）うちは書き出さない
        var short: [UInt8] = [1]
        _ = run(mic: Array(Self.stereoEcho.prefix(5 * Self.fs)), ref: Array(Self.stereoReference.prefix(10 * Self.fs)), ns: true, refChannels: 2,
                after: { short = Self.exported($0) })
        XCTAssertEqual(short.count, 0)

        // 大きさ・版・中身が合わないものは 0 を返し、出力は初回と同じ
        var badSize = state; badSize.removeLast()
        var badVersion = state; badVersion[0] ^= 0xff
        var notFinite = state; notFinite.replaceSubrange(1000..<1004, with: [0, 0, 0xc0, 0x7f]) // NaN
        for bad in [badSize, badVersion, notFinite] {
            var result: Int32 = -1
            let out = run(mic: Self.stereoEcho, ref: Self.stereoReference, ns: true, refChannels: 2,
                          before: { result = sc_dsp_state_import($0, bad, Int32(bad.count)) })
            XCTAssertEqual(result, 0)
            XCTAssertEqual(out, cold)
        }
    }

    /// ファイルへの保存: 学習したものだけ書き、読める。大きさの違うファイルは使わない。UID に区切り文字があっても置き場所の外へ出ない
    func testFilterStore() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("silentcat-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = FilterStore.url(output: "../../etc/passwd", mic: "a/b:c", in: dir)
        XCTAssertEqual(url.deletingLastPathComponent().path, dir.path)
        XCTAssertNotEqual(url, FilterStore.url(output: "other", mic: "a/b:c", in: dir))

        let fresh = sc_dsp_create(48000, 1)
        defer { sc_dsp_destroy(fresh) }
        XCTAssertFalse(FilterStore.save(fresh, to: url)) // 何も覚えていないので書かない
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertFalse(FilterStore.load(fresh, from: url))

        var saved = false
        _ = run(mic: Self.stereoEcho + Self.stereoEcho, ref: Self.stereoReference + Self.stereoReference, ns: true, refChannels: 2,
                after: { saved = FilterStore.save($0, to: url) })
        XCTAssertTrue(saved)
        XCTAssertEqual(try Data(contentsOf: url).count, Int(sc_dsp_state_size(fresh)))
        XCTAssertTrue(FilterStore.load(fresh, from: url))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).count, 1) // 書きかけのファイルが残っていない

        try Data(contentsOf: url).dropLast().write(to: url) // 途中で切れたファイル
        XCTAssertFalse(FilterStore.load(fresh, from: url))
    }

    /// 音楽を止めて話している間（参照は無音、マイクは声と雑音）も、覚えたフィルターを保つ。
    /// 再開した直後の減衰と、無音の後に保存して読み直した後の減衰が、無音を挟まない場合から落ちない。
    /// 実測（最初の 1 秒の減衰）: 無音なし 50.9 dB、無音 20 秒の後 49.5 dB（係数を忘れ続ける処理では 36.0 dB）。
    /// 読み直した後は 54.4 → 53.9 dB（同 31.4 dB）。
    func testSilentReferenceKeepsFilter() {
        var rng = RNG(state: 3)
        let quiet = (Self.speech + Self.speech).map { $0 + 0.003 * rng.next() } // 声と -55 dBFS の雑音を 20 秒
        let silence = [Float](repeating: 0, count: 2 * quiet.count)
        func first(_ mic: [Float], _ out: [Float], at t: Double) -> Double { Self.dB(Self.power(mic, t + 0.2, t + 1.2)) - Self.dB(Self.power(out, t + 0.2, t + 1.2)) }

        let straightMic = Self.stereoEcho + Self.stereoEcho
        var before: [UInt8] = []
        _ = run(mic: Self.stereoEcho, ref: Self.stereoReference, ns: true, refChannels: 2, after: { before = Self.exported($0) })
        let straight = first(straightMic, run(mic: straightMic, ref: Self.stereoReference + Self.stereoReference, ns: true, refChannels: 2), at: 10)

        let gapMic = Self.stereoEcho + quiet + Self.stereoEcho
        let resumed = first(gapMic, run(mic: gapMic, ref: Self.stereoReference + silence + Self.stereoReference, ns: true, refChannels: 2), at: 30)
        var after: [UInt8] = []
        _ = run(mic: Self.stereoEcho + quiet, ref: Self.stereoReference + silence, ns: true, refChannels: 2, after: { after = Self.exported($0) })
        XCTAssertEqual(after.count, before.count)

        func warm(_ state: [UInt8]) -> Double {
            first(Self.stereoEcho, run(mic: Self.stereoEcho, ref: Self.stereoReference, ns: true, refChannels: 2,
                                       before: { _ = sc_dsp_state_import($0, state, Int32(state.count)) }), at: 0)
        }
        let warmBefore = warm(before), warmAfter = warm(after)
        print("silent reference: straight \(straight) dB, resumed \(resumed) dB, reloaded \(warmBefore) -> \(warmAfter) dB")
        XCTAssertGreaterThan(resumed, straight - 4)
        XCTAssertGreaterThan(warmAfter, warmBefore - 3)
    }

    /// 通話相手の声だけがスピーカーから鳴り続けた後（参照は帯域が偏り、間が空く。マイクには手元の声と雑音も入る）も、
    /// 音楽で覚えたフィルターを失わない。音楽を再開した 1〜3 秒後の減衰と、声だけの間に保存して読み直した直後の減衰が、
    /// 声を挟まない場合から落ちない。左だけで覚えた保存や、音量を 18 dB 下げた後の読み込みも、初回より悪くならない。
    /// 実測: 再開の後 60.8 dB（挟まない場合 60.5 dB。覚えた応答を持たない処理では 51.9 dB）、読み直し 59.8 → 60.3 dB（同 36.5 dB）。
    /// 左だけの保存を読んだ 2〜5 秒後 42.4 dB（初回 25.9 dB、同 13.8 dB）。音量 -18 dB の最初の 1 秒 60.3 dB（初回 8.2 dB、同 7.1 dB）
    func testNarrowReferenceKeepsFilter() {
        var rng = RNG(state: 5)
        let gain = Float((Self.power(Self.stereoEcho, 2, 8) / Self.power(zip(Self.echo(of: Self.left), Self.echo(of: Self.right, seed: 11)).map { $0 + 0.7 * $1 }, 2, 8)).squareRoot())
        let far1 = Self.speech, near1 = Array(Self.speech[(5 * Self.fs)...] + Self.speech[..<(5 * Self.fs)]) // 相手と手元が交互に話す
        let farEcho1 = zip(Self.echo(of: far1), Self.echo(of: far1, seed: 11)).map { gain * ($0 + 0.7 * $1) }
        var far: [Float] = [], talk: [Float] = []
        for _ in 0..<6 { far += far1.flatMap { [$0, $0] }; talk += zip(farEcho1, near1).map { $0 + $1 + 0.003 * rng.next() } } // 60 秒
        func at(_ mic: [Float], _ out: [Float], _ a: Double, _ b: Double) -> Double { Self.dB(Self.power(mic, a, b)) - Self.dB(Self.power(out, a, b)) }
        let music2 = Self.stereoEcho + Self.stereoEcho, ref2 = Self.stereoReference + Self.stereoReference

        var before: [UInt8] = [], after: [UInt8] = []
        let straightMic = music2 + Self.stereoEcho
        let straight = at(straightMic, run(mic: straightMic, ref: ref2 + Self.stereoReference, ns: true, refChannels: 2), 21.2, 23)
        _ = run(mic: music2, ref: ref2, ns: true, refChannels: 2, after: { before = Self.exported($0) })
        let mic = music2 + talk + Self.stereoEcho
        // 音楽が戻った直後（1 塊後）、比べ終わる直前（0.2 秒後）、比べ終わった後（0.5 秒後）に保存したもの
        var around: [[UInt8]] = []
        let resumed = at(mic, run(mic: mic, ref: ref2 + far + Self.stereoReference, ns: true, refChannels: 2, each: { dsp, frames in
            if [80 * Self.fs + 480, 80 * Self.fs + 9600, 80 * Self.fs + 24000].contains(frames) { around.append(Self.exported(dsp)) }
        }), 81.2, 83)
        _ = run(mic: music2 + talk, ref: ref2 + far, ns: true, refChannels: 2, after: { after = Self.exported($0) })
        XCTAssertEqual(after.count, before.count)

        func warm(_ state: [UInt8], _ mic: [Float] = Self.stereoEcho) -> Double {
            at(mic, run(mic: mic, ref: Self.stereoReference, ns: true, refChannels: 2,
                        before: { if !state.isEmpty { _ = sc_dsp_state_import($0, state, Int32(state.count)) } }), 0.2, 1.2)
        }
        let warmBefore = warm(before), warmAfter = warm(after)
        print("narrow reference: straight \(straight) dB, resumed \(resumed) dB, reloaded \(warmBefore) -> \(warmAfter) dB")
        XCTAssertGreaterThan(resumed, straight - 4)
        XCTAssertGreaterThan(warmAfter, warmBefore - 3)
        let warmAround = around.map { warm($0) }
        print("saved 1 chunk / 0.2 s / 0.5 s after the music came back, reloaded: \(warmAround) dB")
        XCTAssertEqual(warmAround.count, 3)
        for w in warmAround { XCTAssertGreaterThan(w, warmBefore - 3) }

        // 左だけで覚えた保存: 右は覚えていないので、初回と同じ速さで覚える（左の大きさを基準に右を「覚えた」と扱うと遅い）
        var leftOnly: [UInt8] = []
        let onlyLeft = Self.stereoReference.enumerated().map { $0.offset % 2 == 0 ? $0.element : 0 }
        let leftEcho = Self.echo(of: Self.left).map { gain * $0 }
        _ = run(mic: leftEcho + leftEcho, ref: onlyLeft + onlyLeft, ns: true, refChannels: 2, after: { leftOnly = Self.exported($0) })
        XCTAssertFalse(leftOnly.isEmpty)
        func later(_ state: [UInt8]) -> Double {
            at(Self.stereoEcho, run(mic: Self.stereoEcho, ref: Self.stereoReference, ns: true, refChannels: 2,
                                    before: { if !state.isEmpty { _ = sc_dsp_state_import($0, state, Int32(state.count)) } }), 2, 5)
        }
        let coldLater = later([]), leftLater = later(leftOnly)
        // 音量を 18 dB 下げた後: 大きすぎるフィルターを捨てずに、大きさを合わせる
        let quietMic = Self.stereoEcho.map { $0 * 0.125 }
        let coldQuiet = warm([], quietMic), warmQuiet = warm(before, quietMic)
        print("left-only save: cold \(coldLater) dB, loaded \(leftLater) dB; volume -18 dB: cold \(coldQuiet) dB, loaded \(warmQuiet) dB")
        XCTAssertGreaterThan(leftLater, coldLater - 1)
        XCTAssertGreaterThan(warmQuiet, coldQuiet + 6)
    }

    /// 保存できるのは、広い帯域の音で合計 10 秒以上覚えてから（9 秒では書かない）。読んだフィルターを捨てた後も、そこから数え直す
    func testSaveNeedsTenSeconds() {
        let music = Self.stereoEcho + Self.stereoEcho, ref = Self.stereoReference + Self.stereoReference
        func saved(_ seconds: Double, mic: [Float] = music, state: [UInt8] = []) -> [UInt8] {
            var out: [UInt8] = []
            let n = Int(seconds * Double(Self.fs))
            _ = run(mic: Array(mic.prefix(n)), ref: Array(ref.prefix(2 * n)), ns: true, refChannels: 2,
                    before: { if !state.isEmpty { XCTAssertEqual(sc_dsp_state_import($0, state, Int32(state.count)), 1) } },
                    after: { out = Self.exported($0) })
            return out
        }
        XCTAssertTrue(saved(9).isEmpty)
        let state = saved(11)
        XCTAssertFalse(state.isEmpty)
        // エコーが 20 ms 早く届く（置き場所が変わった）: 読んだフィルターは 1 秒以内に捨てられ、そこから 10 秒
        let moved = Array(music.dropFirst(960)) + [Float](repeating: 0, count: 960)
        XCTAssertTrue(saved(9.5, mic: moved, state: state).isEmpty)
        XCTAssertFalse(saved(12.5, mic: moved, state: state).isEmpty)
    }

    /// 参照の遅れが変わった後（参照の取り方や出力の経路が変わった）の古いフィルターは、捨てて初回の状態から始める。
    /// 持ち続けると、合い直すまでの 10 秒以上、初回より悪い。
    /// 実測（3〜6 秒の減衰）: 初回 31.3 dB、古いフィルターを読んで 27.8 dB（1.2 秒で捨てる。持ち続けると 6.7 dB）。
    func testStaleFilterIsDropped() {
        var state: [UInt8] = []
        _ = run(mic: Self.stereoEcho, ref: Self.stereoReference, ns: true, refChannels: 2, after: { state = Self.exported($0) })
        let moved = Array(Self.stereoEcho.dropFirst(960)) + [Float](repeating: 0, count: 960) // エコーが 20 ms 早く届く
        func reduction(_ out: [Float]) -> Double { Self.dB(Self.power(moved, 3, 6)) - Self.dB(Self.power(out, 3, 6)) }
        let cold = reduction(run(mic: moved, ref: Self.stereoReference, ns: true, refChannels: 2))
        let warm = reduction(run(mic: moved, ref: Self.stereoReference, ns: true, refChannels: 2,
                                 before: { XCTAssertEqual(sc_dsp_state_import($0, state, Int32(state.count)), 1) }))
        print("stale filter: cold \(cold) dB, with the old filter \(warm) dB")
        XCTAssertGreaterThan(warm, cold - 6)
    }

    /// 有限だが極端に大きい標本が入っても、状態が inf / NaN のまま残らない（その後も消え、音が出る）
    func testHugeSamplesDoNotStick() {
        var mic = Self.stereoEcho, ref = Self.stereoReference
        for i in stride(from: 48000, to: 96000, by: 4801) { mic[i] = i % 2 == 0 ? 1e30 : -3e38; ref[2 * i] = 1e25; ref[2 * i + 3] = -3e38 }
        let out = run(mic: mic, ref: ref, ns: true, refChannels: 2)
        XCTAssertTrue(out.allSatisfy { $0.isFinite })
        let reduction = Self.dB(Self.power(mic, 7, 10)) - Self.dB(Self.power(out, 7, 10))
        print("after huge samples: \(reduction) dB, level \(Self.dB(Self.power(out, 7, 10))) dBFS")
        XCTAssertGreaterThan(reduction, 41) // 実測 44.2 dB（入力を抑えないと NaN）
        XCTAssertGreaterThan(Self.power(out, 7, 10), 0) // 無音のまま固まっていない
    }

    /// スピーカーの音量を途中で +12 dB にしても（参照は変わらず、エコーだけ 4 倍）、5 秒後には消えている。
    /// 実測 34.5 dB。
    func testVolumeStepRecovers() {
        let step = 4 * Self.fs
        let mic = Self.stereoEcho.enumerated().map { $0.offset < step ? $0.element * 0.25 : $0.element }
        let out = run(mic: mic, ref: Self.stereoReference, ns: false, refChannels: 2)
        let reduction = Self.dB(Self.power(mic, 9, 10)) - Self.dB(Self.power(out, 9, 10))
        print("after volume step: \(reduction) dB")
        XCTAssertGreaterThan(reduction, 31)
    }

    /// 参照が無音・片側だけ・NaN や無限大入りでも、出力は有限で、マイクより大きくならない
    func testOddReferencesStayFiniteAndQuiet() {
        let n = Self.stereoReference.count
        let silent = [Float](repeating: 0, count: n)
        let leftOnly = Self.stereoReference.enumerated().map { $0.offset % 2 == 0 ? $0.element : 0 }
        var broken = Self.stereoReference
        for i in stride(from: 48000, to: n, by: 9973) { broken[i] = i % 2 == 0 ? .nan : .infinity }
        var brokenMic = Self.stereoEcho
        brokenMic[100_000] = .nan; brokenMic[200_000] = -.infinity
        for (name, mic, ref) in [("silent", Self.stereoEcho, silent), ("left only", Self.stereoEcho, leftOnly),
                                 ("broken ref", Self.stereoEcho, broken), ("broken mic", brokenMic, Self.stereoReference)] {
            let out = run(mic: mic, ref: ref, ns: true, refChannels: 2)
            XCTAssertTrue(out.allSatisfy { $0.isFinite }, name)
            let gain = Self.dB(Self.power(out, 1, 10)) - Self.dB(Self.power(Self.stereoEcho, 1, 10))
            print("odd reference (\(name)): out - mic = \(gain) dB")
            XCTAssertLessThan(gain, 0.5, name)
        }
    }

    /// 同じ 10 秒を 3 回流す（長い動作の短い版。30 分以上の分はオフラインで確かめた）: 有限のまま、後のほうが悪くならない
    func testStaysStableOverTime() {
        let mic = Self.stereoEcho + Self.stereoEcho + Self.stereoEcho
        let ref = Self.stereoReference + Self.stereoReference + Self.stereoReference
        let out = run(mic: mic, ref: ref, ns: true, refChannels: 2)
        XCTAssertTrue(out.allSatisfy { $0.isFinite })
        func reduction(_ from: Double) -> Double { Self.dB(Self.power(mic, from, from + 5)) - Self.dB(Self.power(out, from, from + 5)) }
        print("stability: \(reduction(5)) dB, \(reduction(15)) dB, \(reduction(25)) dB")
        XCTAssertGreaterThan(reduction(25), 58) // 実測 40.1 → 58.0 → 61.4 dB
    }
}
