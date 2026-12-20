# SilentCat

Mac のスピーカーで音楽などを流したまま通話しても、相手にその音が届かないようにする仮想マイク。
マイクの音から、スピーカーから出ている音（エコー）と環境ノイズを取り除き、入力デバイス「SilentCat Microphone」に出す。音声は端末の外に送らず、保存もしない（保存するのは、下の「覚えたフィルター」の係数だけ）。

- macOS 14.2 以上、Apple シリコン。マイクは 48 kHz のもの（内蔵マイクなど）。
- エコー除去・抑圧・ノイズ抑制は自作（`SilentCat/DSP/sc_dsp.cc`。FFT だけ Accelerate）、仮想マイクは自作のドライバー（libASPL）。

## ビルド

Xcode、cmake（ドライバーのビルド）、xcodegen が要る。

```
scripts/verify.sh    # ドライバーとアプリのビルドとテスト。設置も起動もしない
```

できるもの: `build/driver/SilentCat.driver` と `build/xcode/Build/Products/Debug/SilentCat.app`。

既定の署名は ad-hoc で、アプリをビルドし直すたびに権限の確認が出直す。避けるには、`Local.xcconfig`（コミットしない）に自分の証明書を書く。

```
CODE_SIGN_IDENTITY = Apple Development
DEVELOPMENT_TEAM = <Team ID>
```

## ドライバーの設置と取り外し

設置は管理者権限で `/Library/Audio/Plug-Ins/HAL/SilentCat.driver` を置き、coreaudiod を再起動する。**全アプリの音が数秒止まり、通話中なら途切れる。**

```
scripts/build-driver.sh && sudo scripts/install-driver.sh   # 設置
sudo scripts/uninstall-driver.sh                            # 取り外し
```

スクリプトを使わない取り外し: `sudo rm -rf /Library/Audio/Plug-Ins/HAL/SilentCat.driver && sudo killall coreaudiod`。
FineTune などの音量調整アプリを使っていて、coreaudiod の再起動のあとに音の大きさがおかしくなったら、Mac の音量を下げてから、そのアプリを開き直す。
`killall coreaudiod` で反映されないときは `sudo launchctl kickstart -k system/com.apple.audio.coreaudiod`、それでもだめなら再起動。

## 使い方

1. SilentCat.app を起動する（メニューバーに出る）。初回に「マイク」の確認が出る。通話アプリが読み始めたときに「システムオーディオ録音」の確認が出る。両方許可する。
2. Discord などの入力デバイスで「SilentCat Microphone」を選ぶ。通話アプリ側のマイクの権限のほかに、追加の権限は要らない。
3. 通話アプリがマイクを読んでいる間だけ、SilentCat は実際のマイクを使う。

メニュー: 状態の表示、「処理を有効にする」（切ると未処理のマイクを通す。聞き比べ用）、「ノイズ抑制」、「終了」。
SilentCat を終了しても「SilentCat Microphone」は残り、無音を返す。

## 制約

- FineTune（アプリ別の音量調整）が動いているときは、FineTune が鳴らし直した音だけをエコー除去の参照にする。FineTune で「無視」にしたアプリの音と、FineTune が取り付く前の最初の約 0.2 秒の音は消えない。
- マイクが 48 kHz でないと動かない（状態に表示する）。
- 追加の遅れは数十 ms（処理の 16 ms + 2 つのバッファー各 20 ms 前後）。
- 初めて使うスピーカーとマイクの組では、音楽が十分に消えるまで 10 秒ほどかかる。2 回目からは覚えたフィルターで 1 秒ほど。
- スピーカーの歪みのぶんは引けないので、大きな音量では音楽が小さく残る。声と同時に鳴っている帯域の音楽も少し残る。

## 処理の中身

256 フレーム（5.3 ms）ごとに、次の順で処理する。定数は 48 kHz・内蔵スピーカーと内蔵マイクで決めた。

1. 線形のエコー除去: 参照（スピーカーへ送られる音の左右 2 本）から、スピーカーからマイクまでの伝わり方を、区画に分けた周波数領域の適応フィルター（213 ms）で推定して引く。更新は周波数ごとのカルマンフィルター（G. Enzner, P. Vary, Signal Processing 86, 2006。区画への拡張は F. Kuech, E. Mabande, G. Enzner, ICASSP 2014）。声が入ると更新が自動で小さくなる。
2. 残ったエコーの抑圧: 線形の出力とエコーの推定値のパワーの時間変動の相関から、引き残しの割合を周波数ごとに見積もる（J.-M. Valin, IEEE Trans. ASLP 15(3), 2007 の考え方）。下げる量は decision-directed の事前 SNR とウィーナー利得（Y. Ephraim, D. Malah, IEEE Trans. ASSP 32(6), 1984）で、下限は −20 dB。
3. ノイズ抑制（メニューで切り替え）: 最小値の追跡で雑音の底を見積もり（R. Martin, IEEE Trans. SAP 9(5), 2001 の窓の最小値の部分）、最大 8 dB 下げる。

外部のコードの写しは無く、論文の式から書いた。

### 覚えたフィルター

1 で推定した伝わり方の係数（約 164 KB。音は入っていない）を、`~/Library/Application Support/SilentCat/filter-<スピーカーとマイクの組のハッシュ>.bin` に保存し、次に始めるときに読む。
書くのは、通話アプリがマイクを読み終えたとき、スリープの前、アプリの終了時。動かしたまま Mac の電源が落ちた・アプリが異常終了したときは、その回に覚えた分は残らない（前の保存か、初回の状態から始まる）。
消してよい。消すと初回の状態から始まる。

## 手動確認

通話の相手か、通話アプリの録音・マイクテストで聞く。純音は通話アプリの雑音処理で消えることがあるので、声で確かめる。

- 内蔵スピーカーで音楽を流す → 相手に音楽が届かない。同時に話した声が残り、二重にならない。
- 通話中にヘッドホンへ切り替える・抜く、スリープから復帰する、既定の入力を変える、FineTune を終了・起動する → 通話アプリの選択が外れず、数秒で音が戻る。

ライセンス: MIT。同梱・リンクする第三者のコードは `THIRD_PARTY_NOTICES.md`。
