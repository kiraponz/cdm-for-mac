# CDM for Mac 0.6.0

初回公開向けの実験的リリースです。CD Manipulator 2.70 Finalを参考に、AppKit／Swift 6でmacOS向けに再設計しています。

## ダウンロード

- `CDM-for-Mac-0.6.0.zip`：Intel Mac／Apple Silicon Mac対応Universalアプリ
- `CDM-for-Mac-0.6.0.zip.sha256`：ダウンロード検証用SHA-256

初回起動は、展開したアプリをcontrol-click（右クリック）して「開く」を選択してください。Developer ID署名及びnotarizationは行っていません。

2ファイルを同じフォルダへ保存し、Terminalで次を実行するとダウンロードを検証できます。

```sh
shasum -a 256 -c CDM-for-Mac-0.6.0.zip.sha256
```

## 主な機能

- CDドライブ列挙、TOC／Raw TOC／ATIP／CD-TEXT／SubQ情報
- `.img + .cue`イメージ作成とトラック別WAV／ISO／raw抽出
- CUE／IMG／ISO書込み、CD-RW消去、CD複製
- ISO 9660／Joliet及びオーディオCDマスタリング
- Subchannel／C2付き高度イメージ、マルチセッション保存・追記
- 読取り再試行、チャンク分割、POSIX rawフォールバック

## 既知の制限

- macOS 13以降が必要です。
- Apple SiliconはUniversal binary生成まで確認済みで、実機受入試験は未完了です。
- App Sandboxは無効です。
- MMC、raw subchannel、CD書込みの成否はドライブ及びUSB bridgeに依存します。
- Mode 2 Form 2は2048-byte ISOへ変換できません。2352-byte rawで保存してください。
- Developer ID署名、notarization、DMG及び自動更新には未対応です。

## ライセンスと注意

非商用利用・非商用再配布に限定されます。CD書込み、追記、消去は実メディアを変更するため、重要なディスクでは試さないでください。詳細は配布物の`LICENSE`と`ACKNOWLEDGEMENTS.txt`を確認してください。

