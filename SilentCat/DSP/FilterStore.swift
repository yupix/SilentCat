import CryptoKit
import Foundation

/// 覚えたフィルター（スピーカーからマイクまでの伝わり方の係数。音は入っていない）の置き場所と読み書き。
/// 次に始めたとき、最初から音楽が消えるようにする。呼ぶのは IO が止まっている間だけ。
/// 失敗しても何もしない（初回として始まるだけ）。
enum FilterStore {
    static var directory: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("SilentCat", isDirectory: true)
    }

    /// スピーカーとマイクの組ごとに 1 つ。UID はそのままパスに使わず、ハッシュにする（区切り文字や長さを気にしないため）
    static func url(output: String, mic: String, in directory: URL) -> URL {
        let hash = SHA256.hash(data: Data((output + "\n" + mic).utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("filter-\(hash).bin")
    }

    @discardableResult
    static func load(_ dsp: OpaquePointer?, from url: URL) -> Bool {
        let size = Int(sc_dsp_state_size(dsp))
        // 大きさの違うファイルは読みもしない。版と中身は sc_dsp_state_import が確かめ、合わなければ何も変えない
        guard size > 0, (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) == size,
              let data = try? Data(contentsOf: url), data.count == size else { return false }
        return data.withUnsafeBytes { sc_dsp_state_import(dsp, $0.baseAddress, Int32(size)) } == 1
    }

    @discardableResult
    static func save(_ dsp: OpaquePointer?, to url: URL) -> Bool {
        var data = Data(count: Int(sc_dsp_state_size(dsp)))
        let size = Int32(data.count)
        // 学習が足りない・発散した直後は 0 が返る。そのときは前の保存を残す
        guard size > 0, data.withUnsafeMutableBytes({ sc_dsp_state_export(dsp, $0.baseAddress, size) }) == size else { return false }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic) // 別名で書いてから置き換えるので、途中で落ちても壊れた中身は残らない
            return true
        } catch { return false }
    }
}
