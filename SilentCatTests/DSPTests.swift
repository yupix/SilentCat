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
    func run(mic: [Float], ref: [Float], ns: Bool, bypass: Bool = false, chunk: Int = 480, refChannels: Int = 1) -> [Float] {
        let dsp = sc_dsp_create(Int32(Self.fs), ns ? 1 : 0)
        XCTAssertNotNil(dsp)
        defer { sc_dsp_destroy(dsp) }
        var out = [Float](repeating: -9, count: mic.count / chunk * chunk)
        for at in stride(from: 0, to: out.count, by: chunk) {
            mic.withUnsafeBufferPointer { m in
                ref.withUnsafeBufferPointer { r in
                    sc_dsp_capture(dsp, m.baseAddress! + at, 1, r.baseAddress! + at * refChannels, Int32(refChannels), Int32(chunk), bypass ? 1 : 0)
                }
            }
            out.withUnsafeMutableBufferPointer { o in _ = sc_dsp_render(dsp, o.baseAddress! + at, 1, Int32(chunk)) }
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

    /// 左右で違う音楽が消える。参照を左右の平均の 1 本にすると、左右の差の成分が引けずに落ちる。
    /// 実測: 左右別々で 28.1 dB、平均の 1 本で 11.5 dB。
    func testStereoMusicIsRemoved() {
        let out = run(mic: Self.stereoEcho, ref: Self.stereoReference, ns: false, refChannels: 2)
        let reduction = Self.dB(Self.power(Self.stereoEcho, 5, 10)) - Self.dB(Self.power(out, 5, 10))
        print("stereo echo reduction: \(reduction) dB")
        XCTAssertGreaterThan(reduction, 24)
    }

    func checkEchoRemoved(ns: Bool) {
        let out = run(mic: Self.echoOnly, ref: Self.reference, ns: ns)
        let reduction = Self.dB(Self.power(Self.echoOnly, 5, 10)) - Self.dB(Self.power(out, 5, 10))
        print("echo reduction ns=\(ns): \(reduction) dB")
        XCTAssertGreaterThan(reduction, 20)
    }

    func checkBypass(ns: Bool) {
        let ramp = (0..<4800).map { Float($0 + 1) }
        let out = run(mic: ramp, ref: ramp, ns: ns, bypass: true)
        let first = out.firstIndex { $0 != 0 }!
        XCTAssertEqual(first, 480) // 20 ms たまってから出し始める
        XCTAssertEqual(Array(out[first..<4800]), Array(ramp[0..<(4800 - first)]))
    }

    func testEchoIsRemoved() { checkEchoRemoved(ns: false) }
    func testEchoIsRemovedWithNoiseSuppression() { checkEchoRemoved(ns: true) }
    func testBypassPassesMicThrough() { checkBypass(ns: false) }
    func testBypassPassesMicThroughWithNoiseSuppression() { checkBypass(ns: true) }

    /// ステレオの音楽が声より 10 dB 大きいダブルトークで、声が残る。平均ではなく 100 ms の窓ごとに見る
    /// （実機では、平均は残っていても、帯域ごと・短い間だけ声がほぼ消えた）。
    /// 比べる相手は、声だけを同じ処理に通した出力（処理そのものの位相のずれを数えないため）。
    /// 実測（全体の下位 10% / 高域の下位 10%）: 今の調整値 -5.9 / -4.0 dB、実機で声の高域が消えた組み合わせ
    /// （短いフィルターで、高域のしきい値と響きの見積もりが前のまま）-10.0 / -8.0 dB、長いフィルターの前の値 -8.4 / -7.2 dB、
    /// AEC3 の既定値は全体で -36 dB。しきい値は今の値から約 2 dB の余裕（処理は決定的なので、値は毎回同じ）。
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
        XCTAssertGreaterThan(highLow, -6)
        XCTAssertGreaterThan(median, -4)
        XCTAssertGreaterThan(low, -8)
        XCTAssertLessThan(lost, 0.12)
    }

    func testRingBounds() {
        let dsp = sc_dsp_create(48000, 0)
        defer { sc_dsp_destroy(dsp) }
        var out = [Float](repeating: -9, count: 4800)
        XCTAssertEqual(sc_dsp_render(dsp, &out, 1, 4800), 0) // 何も積んでいない
        XCTAssertEqual(out, [Float](repeating: 0, count: 4800))

        // 100 ms を超えて積む → 取れるのは最新の 20 ms
        let ramp = (0..<24000).map { Float($0 + 1) }
        sc_dsp_capture(dsp, ramp, 1, ramp, 1, 7200, 1)
        XCTAssertEqual(sc_dsp_render(dsp, &out, 1, 4800), 960)
        XCTAssertEqual(Array(out[0..<960]), Array(ramp[(7200 - 960)..<7200]))
        XCTAssertEqual(Array(out[960...]), [Float](repeating: 0, count: 4800 - 960))

        // 出力側が読まないままリングの容量（16384）を超えて積む → 未読の場所は上書きせず、入らない分を捨てる。
        // 入ったのは 10 ms × 34 個（16320 フレーム）で、取れるのはその最後の 20 ms
        sc_dsp_capture(dsp, ramp, 1, ramp, 1, 24000, 1)
        XCTAssertEqual(sc_dsp_render(dsp, &out, 1, 4800), 960)
        XCTAssertEqual(Array(out[0..<960]), Array(ramp[(16320 - 960)..<16320]))

        // ステレオの出力は全チャンネル同じ値。参照なし（NULL）でも落ちない
        var stereo = [Float](repeating: -9, count: 2 * 960)
        sc_dsp_capture(dsp, ramp, 1, nil, 0, 960, 1)
        XCTAssertEqual(sc_dsp_render(dsp, &stereo, 2, 960), 960)
        XCTAssertEqual(stereo[0], 1); XCTAssertEqual(stereo[1], 1); XCTAssertEqual(stereo[1919], 960)

        XCTAssertNil(sc_dsp_create(44100, 0))
    }

    /// 10 ms の倍数でない大きさ（512）で呼んでも、順序と個数が合う
    func testOddChunkKeepsOrderAndCount() {
        let ramp = (0..<51200).map { Float($0 + 1) }
        let out = run(mic: ramp, ref: ramp, ns: false, bypass: true, chunk: 512).prefix(51200).filter { $0 != 0 }
        XCTAssertEqual(Array(out), Array(ramp[0..<out.count])) // 抜けも重なりもない
        XCTAssertGreaterThan(out.count, 51200 - 2400)          // 残りは 10 ms の端数とリングの中だけ
    }
}
