# PalmUnlock (`palm-unlock-macos`)

USB 接続の Fujitsu PalmSecure SL / V2 センサーを macOS 上で直接制御し、手のひら静脈認証と macOS ロック画面の自動解除を行うツール群です。

- `palm_auth`: 静脈テンプレートを登録・照合・確認する CLI ツール
- `PalmUnlock.app`: ロック画面でパスワード入力欄がアクティブな間だけ静脈をスキャンし、認証に成功するとロックを解除するメニューバー常駐アプリ

> [!WARNING]
> 本プロジェクトは非公式の実験的ソフトウェアであり、富士通株式会社とは一切関係ありません。
> macOS の Touch ID / FileVault を置き換えるものではなくキーチェーンに保存したパスワードを使ってロック画面解除の利便性を高めるツールです。利用に伴うリスクを理解したうえでご使用ください。

---

## 主な特徴

- ドライバ不要・ローカル完結
  - `libusb` 経由でユーザー空間からセンサーと直接通信します。`sudo` やカーネル拡張は不要です。
  - 近赤外線画像から手のひら ROI と静脈特徴（マルチスケール Hessian リッジ強度 + 方位場）を抽出し、すべてローカルで照合します。生画像はディスクに保存しません。
  - 登録済みテンプレートは `~/.palmsecure/default.pvdb` にパーミッション `0600` で保存されます。
- 日ごとの姿勢・明るさ差への対応
  - 距離連動＋クローズドループの自動露出制御（AE）と静止判定により、手ブレや白飛びを抑制します。
  - 回転・スケール・平行移動の粗密探索により、かざし方のわずかなズレを吸収します。
- ロック画面向けの安全設計 (`PalmUnlock.app`)
  - ロック画面でパスワード入力欄にフォーカスが移っていない間はスキャンせず、センサー LED を消灯して失敗カウントも行いません（デフォルト ON）。
  - 照合に連続で 3 回（デフォルト）失敗すると即座にスキャンを停止し、手動で `Reset Lockout` するまで再開しないモードを標準で有効にしています。
  - 注入先プロセスが Apple 署名済み `com.apple.loginwindow` であり、フォーカス対象が有効かつ空の `AXSecureTextField` であることを確認できた場合のみパスワードを入力します（Fail-closed）。
  - パスワードは端末限定のキーチェーンに `ThisDeviceOnly`（iCloud キーチェーン非同期）で保存し、ロック画面上ではダイアログを表示しない非対話アクセスのみ許可します。

---

## 動作環境

- OS: macOS 14 以降（Apple Silicon / macOS 26.3 で動作確認済み）
- ツール: Xcode Command Line Tools (`clang`, `swiftc`)、Homebrew (`libusb`)
- 対応センサー
  - Fujitsu PalmSecure SL (`VID: 0x04c5`, `PID: 0x125a`、実機検証済み)
  - Fujitsu PalmSecure V2 (`VID: 0x04c5`, `PID: 0x1084`、同一プロトコル対応)

---

## セットアップ

### 1. 依存パッケージのインストールとビルド

```sh
brew install libusb
make
```

成功すると、CLI の `./palm_auth` とアプリバンドルの `./PalmUnlock.app` が生成されます。

### 2. 手のひら静脈テンプレートの登録

センサーを USB 接続した状態で、手のひらをセンサーから 4〜8cm 上にかざして 5 サンプル登録します。各サンプルの間で一度手を離してください。

```sh
./palm_auth enroll
```

登録後、テンプレート情報（相互類似度行列）と単体での照合精度を確認できます。

```sh
./palm_auth info
./palm_auth verify
```

### 3. `PalmUnlock.app` のインストールと起動

```sh
make install-app
open /Applications/PalmUnlock.app
```

> [!TIP]
> デフォルトのアドホック署名（`SIGN_ID=-`）では再ビルドのたびに署名が変わり、アクセシビリティ権限やキーチェーンの「常に許可」を再承認する必要があります。
> 「キーチェーンアクセス」で自己署名のコード署名証明書（例: `PalmUnlock Local Sign`）を作成し、以下のように指定してビルド・インストールすると再ビルド時も権限を維持できます。
> ```sh
> make clean && make install-app SIGN_ID="PalmUnlock Local Sign"
> ```

### 4. アプリの初期設定

メニューバーの手のひらアイコンを開き、以下の順に設定と確認を進めます。

1. `Grant Accessibility Permission...` から「システム設定 > プライバシーとセキュリティ > アクセシビリティ」で `PalmUnlock` のアクセシビリティ権限を許可します。
2. `Set Login Password in Keychain...` から macOS のログインパスワードを登録します。登録したパスワードは端末限定のキーチェーンに保存されます。初回や再ビルド後に `Authorize Keychain Access (Click Always Allow)...` が表示された場合は、デスクトップ上で実行して「常に許可」を選択してください。
3. ロック前の事前テストとして、`Test Palm Verify Now...` で静脈照合が通ることを確認します。
4. ロック画面で動作を確認します。画面をロックし、パスワード入力欄がアクティブな状態で手をかざすと自動解除されます。

---

## メニューバー項目の概要

| 項目 | 説明 |
| --- | --- |
| `Enable Palm Lock-Screen Unlock` | ロック画面での自動スキャンの ON / OFF |
| `Only Scan When Password Field Active` | パスワード入力欄がフォーカスされている間のみスキャン（デフォルト ON） |
| `Stay Disabled After Lockout (Manual Reset)` | ロックアウト発生後、パスワードで復帰しても手動リセットまで無効を維持（デフォルト ON） |
| `Lockout Limit (N attempts)` | ロックアウトまでの失敗回数（2 / 3 / 5 回、デフォルト 3 回） |
| `Reset Lockout & Resume PalmUnlock` | ロックアウト状態を解除して再開 |
| `Sound Feedback` | 認証成功・失敗・ロックアウト時の効果音 |
| `Test Palm Verify Now...` | デスクトップ上で単発の静脈照合をテスト |
| `Open Log File` | 動作ログ (`~/.palmsecure/palmunlock.log`) を開く |

---

## セキュリティ上の注意と制約

- 再起動直後や FileVault 解除画面では使えません。メニューバーアプリはログイン済みユーザーセッション上で動作するため、これらの画面では従来通りパスワードを入力してください。
- キーチェーン保管のトレードオフがあります。本アプリはログインパスワードをローカルキーチェーンから読み出して `loginwindow` に送信します。生体認証の誤受入（FAR）対策として失敗回数制限と入力欄限定スキャンを備えていますが、高セキュリティ要件の環境での利用は推奨しません。
- 生体データ（`~/.palmsecure/default.pvdb` の静脈テンプレート）およびログ（`~/.palmsecure/palmunlock.log`）には利用者固有の情報が含まれるため、リポジトリにコミットしたり第三者と共有したりしないでください。

---

## ディレクトリ構成

```text
.
├── Makefile
├── palm_usb.h / palm_usb.c        # libusb 通信・XOR マスク交換・センサー制御
├── palm_vein.h / palm_vein.c      # ROI 抽出・Hessian 静脈特徴抽出・照合・DB I/O
├── palm_auth.c                    # CLI ツール (enroll / verify / info / bench-self)
└── app/
    ├── main.swift                 # アプリエントリポイント
    ├── AppDelegate.swift          # メニューバー UI・状態管理・ロックアウト制御
    ├── LockScreenMonitor.swift    # ロック状態・ディスプレイ状態・入力欄監視
    ├── PalmScanner.swift          # 静脈スキャン専用スレッド・自動露出制御
    ├── PasswordInjector.swift     # loginwindow 検証・AXSecureTextField 判定・入力注入
    ├── KeychainStore.swift        # ローカルキーチェーン保存・非対話読み出し
    ├── kc_helper.c                # SecKeychainSetUserInteractionAllowed ラッパー
    ├── PalmUnlock-Bridging-Header.h
    └── Info.plist
```

---

## 謝辞・参考

- [MagicalTux/palmsecure](https://github.com/MagicalTux/palmsecure): PalmSecure USB プロトコルのコマンド体系・マスク交換手順の参考
- [RyouDYFZ/RecognizeMe](https://github.com/RyouDYFZ/RecognizeMe): macOS ロック画面自動解除アーキテクチャの参考

本リポジトリに含まれるソースコードはすべて独自に実装されています。

## ライセンス

[MIT License](LICENSE)
