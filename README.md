# CDM for Mac

CD Manipulator 2.70 Finalを参考に、macOS向けに再設計した非商用フリーウェアです。バージョン0.6は高度読取り、raw subchannel付き書戻し、multi-session追記、CD-TEXT、データ／オーディオCDマスタリングに対応します。

> [!WARNING]
> 開発中の実験的ソフトウェアです。CD書込み、追記、CD-RW消去は実メディアを変更するため、重要なディスクでは試さないでください。

## 必要環境

- macOS 13以降
- Intel MacまたはApple Silicon Mac
- Xcode 26以降
- USBまたは内蔵のCD対応光学ドライブ

## ビルド

`CDMForMac.xcodeproj`をXcodeで開き、`CDMForMac` schemeを実行してください。アプリはApp Sandboxを使用しません。これは`/dev/rdiskN`から2352-byte raw sectorを読み取るためです。

初回起動時にmacOSからリムーバブルボリュームへのアクセスを確認された場合は「許可」を選択してください。拒否した場合は「システム設定 > プライバシーとセキュリティ > ファイルとフォルダ」でCDM for Macのリムーバブルボリュームを許可できます。

コマンドラインでは次のようにテストできます。

```sh
xcodebuild -project CDMForMac.xcodeproj -scheme CDMForMac -destination 'platform=macOS' test
```

ReleaseのUniversalアプリは次のコマンドで作成できます。

```sh
xcodebuild -project CDMForMac.xcodeproj -scheme CDMForMac -configuration Release \
  -destination 'generic/platform=macOS' ARCHS='x86_64 arm64' ONLY_ACTIVE_ARCH=NO build
```

## 配布版の起動

GitHub ReleasesからZIPをダウンロードして展開してください。この配布物はDeveloper ID署名及びnotarizationを行っていないため、初回は`CDM for Mac.app`をcontrol-click（右クリック）し、「開く」を選択してください。

アプリ内部の実行ファイルだけでは動作しません。`CDM for Mac.app`バンドル全体を使用してください。

## Releaseパッケージの作成

次のスクリプトはUniversal Releaseをビルドし、コード署名とarchitectureを検証したうえで、アプリ、ライセンス、説明書をZIPへまとめ、SHA-256を生成します。

```sh
./Scripts/package_release.sh
```

成果物はGit管理対象外の`dist/`へ作成されます。

- `dist/CDM-for-Mac-0.6.0.zip`
- `dist/CDM-for-Mac-0.6.0.zip.sha256`

管理者向けの初回公開操作は[`PUBLISHING.md`](PUBLISHING.md)にまとめています。

`HardwareIntegrationTests.testCreatesImageFromConnectedCD`は通常はスキップされます。全CDを実際に読む場合はXcodeのScheme > Test > Argumentsで、用意済みの`CDM_RUN_FULL_DISC_IMAGE`環境変数を有効にしてください。約623MBのテストCDでは数分かかります。出力はテスト後に削除されます。

## 0.6の機能

- 光学ドライブの列挙と選択
- CD-ROM/CD-R/CD-RWの認識
- TOCとトラック情報の表示
- TOCをUTF-8のテキスト、CSV、HTML、CUEへ保存
- ドライブ／メディア能力の詳細表示、トレイ開閉、排出
- Raw TOCのバイナリ／Hex text保存
- macOS標準`drutil`を使ったSubQのMCN/ISRC、ATIP、CD-TEXT情報の表示・保存
- `DKIOCCDREAD`を使った2352-byte main channel、Q-only、96-byte raw P-W、C2 error pointerの能力検出と読取り
- native SubQ走査、CRC検査、Track/Index遷移、pregap、MCN、ISRCの表示とText/CSV保存
- 読取り方式（自動／IOKit READ CD／POSIX raw）と1x〜16x／最高速度の指定。自動では、途中またはlead-out直前でIOKit READ CDが失敗した範囲をPOSIX rawで再取得。POSIX rawは光学ドライブ互換性のため2352-byte単位で読み、短い読取りは未取得分を継続する
- single-session CDから`.img + .cue`を作成
- トラック単位の読取り
  - Audio: 44.1kHz / 16-bit / stereo WAV
  - Mode 1、Mode 2 Form 1: 2048-byte user dataのISO
  - データトラック共通: 2352-byte raw BIN
- 再試行回数、再試行間隔、チャンクサイズ、WAV左右交換、詳細ログの設定
- 再試行後に中止するか、欠損sectorをモードに合わせてゼロ埋めし継続する読取り救済設定
- 進捗表示、キャンセル、一時ファイル後始末、既存ファイル保護、ログ保存
- 単一BINARYファイルを参照するCUE/IMG、および2048-byte sector ISOのCD-R/RW書込み
- 書込み速度、TAO/SAO、書込み後検証、テスト書込み、バッファアンダーラン防止、完了時排出の設定
- CD-RWの高速消去・完全消去
- 同じドライブを使う「一時イメージ作成 → メディア交換 → 書込み」方式のCD複製
- フォルダからISO 9660/Jolietイメージを作成し、任意で続けてCDへ書込み
- 44.1 kHz／16 bit／stereo PCM WAVと2352-byte整列済みraw CDDAを選択順にまとめるオーディオCDマスタリング
  - `.img`: CDDA big-endian PCM、2352 bytes/sector
  - `.cue`: track境界とINDEX 01
  - `.cdtext.json`: album／performer／track titleを保持するUTF-8 sidecar
- 対応ドライブでのCD-TEXT生成・書込み。Latin-1で表現できない日本語はShift-JIS CD-TEXTを使用
- appendable CD-R/RWへ新しいsessionを追記し、書込み後も追記可能にする設定
- SubchannelまたはC2指定時の高度イメージセット
  - `.img`: 2352 bytes/sector main channel
  - `.sub`または`.subq`: raw P-WまたはQ-only
  - `.c2`: 294 bytes/sector C2情報（指定時）
  - `.cdm.json`: session、track、TOC、fingerprintを保持するメタデータ
  - `.errors.txt`: 再試行、ゼロ埋め、C2検出記録
- Subchannel付き高度イメージによるマルチセッションCDの保存とセット整合性検証
- `.img + .sub + .cdm.json`高度イメージの書戻し。session配列とtrack modeを復元し、raw P-WのR-W channelを供給
- オリジナル版付属のメイン操作アイコンとアプリアイコン

Mode 2 Form 2はISOへ変換できないため、raw BINで保存してください。MMC高度読取りとraw書込みの対応可否はドライブ、USB変換、firmwareに依存します。DiscRecordingのraw subchannel APIではP/Qをドライブが再生成し、保存済みraw P-WのR-Wをそのまま書きます。このため物理sectorの全96 bytesをbit-for-bit複製する機能ではありません。Q-only `.subq`は書戻し対象外です。

追記はメディアがappendableと報告された場合だけ選択できます。CD-TEXTは約3KBのRed Book上限と文字コード制限を事前検査します。WAVのsample rate変換、量子化bit数変換、channel変換は行わず、条件に合わないファイルは拒否します。

書込み、追記、消去は開始直前に確認画面を表示します。実メディアを変更するため、重要なディスクを挿入した状態では操作しないでください。成否は光学ドライブ、USB変換、firmware、メディアの組合せにも依存します。

## ライセンス

本プロジェクトは非商用利用及び非商用再配布に限定されます。詳細は[`LICENSE`](LICENSE)及びアプリに同梱される`Acknowledgements.txt`を参照してください。
