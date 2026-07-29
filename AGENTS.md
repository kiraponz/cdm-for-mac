# CDM for Mac - エージェント向けプロジェクト情報

## 現在の状態

- `CDMForMac.xcodeproj`に、AppKit／Swift 6のmacOS 13以降向け0.6.0が実装されている。UIはプログラムコードで構築し、Storyboard/XIBは使用しない。
- `CDMForMac/`がアプリ本体、`CDMForMacTests/`がdomain、TOC、imager、実ドライブ統合テストである。
- DiscRecordingでドライブを列挙し、IOKitのIOCDMediaからBSD名、media size、Raw TOCを取得する。raw sectorは`/dev/rdiskN`から2352 bytes単位で読むため、App Sandboxは無効。
- 0.5はCラッパー`CDMIOKitCD`からIOCDMedia BSD ioctlを呼び、main channel、Q-only、96-byte raw P-W、C2、MCN/ISRC、TOC format、速度取得・設定を扱う。`BSDMMCTransport`で能力を個別probeし、通常読取りは非対応時にPOSIX rawへフォールバックする。
- 自動読取りは`RecoveringSectorSource`でMMCとPOSIX rawを同時に準備する。能力probe後にMMCが途中またはlead-out直前で失敗した場合、同じLBA範囲をPOSIX rawから取得する。通常イメージ、トラック抽出、高度イメージのmain channelで共通利用し、切替えはログへ記録する。明示的な`IOKit READ CD`では自動切替えない。
- 一部のUSB光学ドライブは`/dev/rdiskN`への複数sector一括`pread`をディスク後半でEIOにする一方、`lseek + read`による2352-byte単位の取得には成功する。`POSIXRawSectorSource`は専用descriptorをロックし、1 raw sectorずつ読み、短いreadの残量取得・EINTR・一度の再openを処理する。外側の読取り処理は失敗したチャンクを二分して1 sectorまで再試行する。
- `SubQAnalyzer`は全sectorを64-sector chunkで走査し、Q CRC、Track/Index遷移、時間不連続、MCN、ISRCを解析する。`AdvancedDiscImager`は`.img`、`.sub`/`.subq`、任意`.c2`、`.cdm.json`、`.errors.txt`とsingle-session時の`.cue`を一時ファイルから原子的に確定する。マルチセッション保存にはSubchannel指定を必須とする。
- 0.6は`AudioMasteringBuilder`で44.1kHz/16-bit/stereo PCM WAVをCDDA big-endianへ変換し、2352-byte raw CDDAと混在した`.img + .cue + .cdtext.json`を原子的に生成する。WAVのresample、bit depth変換、channel変換は行わない。
- `CDMDiscRecordingBridge`は高度イメージのtrack/sessionを`DRTrack` layoutへ変換し、`.sub`のraw P-Wをproducer callbackでmain dataとinterleaveする。公開DiscRecording APIの仕様上P/Qはドライブが再生成し、bit-for-bitで戻せるのはR-W channelである。Q-only `.subq`は書戻さない。
- 書込み設定はblank discへの新規書込みとappendable discへのsession追記を区別し、`DRBurnOverwriteDiscKey`と`DRBurnAppendableKey`を明示する。CD-TEXT sidecarがあれば`DRCDTextBlock`を生成し、容量とLatin-1／Shift-JIS表現可否を検査して`DRCDTextKey`へ設定する。
- `ISOImageBuilder`は`hdiutil makehybrid`を子processとして使い、同一ディレクトリのUUID付き一時ISOへ生成して成功時だけ置換する。`DiscMetadataService`は`drutil`の読取り専用コマンドを選択ドライブに対して実行し、キャンセル時にprocessを終了する。
- CUE書込みは単一の同一フォルダ内`FILE ... BINARY`、連番TRACK、`AUDIO`／`MODE1/2352`／`MODE2/2352`、`INDEX 00/01`に限定する。ISOは2048-byte整列を検査する。書込み速度、TAO/SAO、verify、test write、underrun protection、完了時ejectを設定できる。
- メイン操作ボタンは参照元のBMP、アプリ／Dockアイコンは参照元の`res/cdm.ico`から生成した`CDMForMac/CDMForMac.icns`を使用する。
- コード生成型AppKitアプリで同一Bundle IDのlocal buildを置換した際にもDockアイコンが白紙化しないよう、`main.swift`でbundle内の`CDMForMac.icns`をrun loop開始前に`NSApplication.applicationIconImage`へ明示設定する。
- 元の4-bit `cdm.ico`はAppKitで可視pixelのalphaが1〜16/255としてdecodeされるため、`Scripts/generate_app_icon.swift`で透過maskを二値化し、図柄を完全不透明に補正してから全iconsetサイズを生成する。
- 複製はUUID付き一時フォルダで`.img + .cue`を作成し、元CD排出、空CD確認、容量確認、明示確認、書込みの順に行い、成功・失敗・キャンセル後に一時フォルダを削除する。
- トラック別音声は2352-byte PCM sectorを44.1 kHz / 16 bit / stereo WAVへ格納する。データはMode 1とMode 2 Form 1を2048-byte ISOへ変換でき、Mode 2 Form 2は破損を避けて拒否する。設定で2352-byte raw BINとして保存可能。
- トラック読取りも同一ディレクトリのUUID付き`.partial`へ出力し、メディアfingerprint確認後にだけ完成ファイルへ置換する。キャンセル・失敗時は一時ファイルを削除し、既存ファイルを保持する。
- Releaseは`ARCHS='x86_64 arm64' ONLY_ACTIVE_ARCH=NO`でUniversal化し、Sign to Run Locallyを使用する。Developer ID、notarization、DMGは未対応。
- 全ディスクの実機テストはSchemeの無効化済み環境変数`CDM_RUN_FULL_DISC_IMAGE`を有効にした時だけ走る。通常のテストでは接続CDの認識までを検証し、ドライブやCDがなければskipする。書込み・消去はユーザーがテスト用メディアを明示的に用意した手動受入試験でのみ実行する。
- `Reference/cdm270-src/` は Windows 用 **CD Manipulator 2.70 Final** の参照実装（約 2.1 万行、Visual C++ 7.1 / Win32 / MFC、32 bit、MBCS）である。
- 参照実装の機能概要は `Reference/cdm270-src/APP_OVERVIEW_JA.md` にまとまっている。
- 参照ソースの多くは CP932/Shift_JIS、CRLF で保存されている。調査時に文字化けする場合は `iconv -f CP932 -t UTF-8` などで読み、安易に一括変換しない。

## 作ろうとしているもの

Mac 上で CD-R/RW と CD-ROM を扱うデスクトップツールを作る。元アプリは通常のファイルコピーアプリではなく、光学ドライブへ SCSI/MMC コマンドを発行して次を行う。

- ドライブ列挙、INQUIRY、能力確認、トレイ操作、ディスク再認識
- TOC / Raw TOC / ATIP / CD-TEXT / SubQ の読取りと表示・保存
- 音楽 CD、データ CD、mixed-mode、複数トラック、マルチセッションのイメージ化
- トラック単位の WAV（44.1 kHz / 16 bit / stereo）または ISO 抽出
- CUE + raw image からの書込み、CD-RW の高速・完全消去、複製
- ファイルツリー、ISO、raw image、WAV からの ISO/Joliet マスタリングと書込み
- pregap、ISRC、MCN、CD-TEXT、サブチャンネル、ECC/EDC の解析・生成

主な成果物は `.img`（1 sector = 2352 bytes）と `.cue`。高度な読取りでは `.sub`（1 sector = 96 bytes）、`.pre`、`.ccd` または CD Manipulator 独自メタデータも併用する。トラック抽出は音声を `.wav`、データを `.iso` として出力する。

## 参照実装の構造

- `CDM.cpp`, `CDMDlg.*`: MFC アプリの起動とメイン画面。各ユーザー操作の入口。
- `CDController.*`: UI/処理層から見たファサード。transport、MMC reader、subcode reader、writer を束ねる。
- `Aspi.*`, `AspiDriver.*`, `SptiDriver.*`: Windows 固有 transport。ASPI DLL または `IOCTL_SCSI_PASS_THROUGH_DIRECT` を使うため、Mac 版では置換必須。
- `MMCReader.*`, `MMCSubcodeReader.*`, `MMCWriter.*`: MMC CDB の組立てと sense data の取得。READ TOC、READ CD、READ CD MSF、MODE SENSE/SELECT、WRITE(10)、SEND CUE SHEET、BLANK などを発行する。
- `ReadThread*.cpp`, `ReadProgressDialog.*`: 全体/トラック読取り。single-session、raw subchannel を伴う multi-session、比較モードが別実装。
- `CDWriter.*`, `WriteThread.*`, `WriteProgressDialog.*`: CUE/image の解釈、SAO/RAW 書込み、mastering 書込み。
- `CueSheetParser.*`: CUE の狭いサブセット（単一 `FILE ... BINARY`、連番 `TRACK`、`AUDIO` / `MODE1/2352` / `MODE2/2352`、`INDEX 00/01`）を扱う。
- `ImageFile.*`: 2352-byte sector image、96-byte subchannel、WAV ヘッダーの入出力。
- `CDType.*`: MSF/LBA 変換と TOC/track の中心モデル。CD の基準は 75 frames/sec、通常の `00:02:00` = LBA 0（150 frame offset）。
- `CheckSector.*`, `ECCEDC.cpp`: raw sector の mode 判定、scramble、EDC/ECC 検査・生成。
- `SubCodeGenerator.*`, `SubcodeGeneratorMS.*`, `PregapAnalyzer.*`, `SubQThread.*`: subchannel、pregap、ISRC/MCN 関連。
- `IsoCreator.*`, `IsoWriter.*`, `DirStructure.*`, `FileList.*`, `Mastering*`: ISO 9660/Joliet イメージと mastering UI。
- `Setting.*`, `Language.*`, `ThemeController.*`, `LogWindow.*`, `TocWindow.*`: INI 設定、多言語、スキン、ログ、TOC 表示/書出し。

## 主要ワークフロー

1. 起動時に設定を読み、ASPI/SPTI transport を生成してドライブを列挙する。
2. 選択ドライブへ Raw TOC を要求し、track type、session、開始/終了 MSF を `TableOfContents` に整形する。
3. 読取り時は drive/track capability に応じて複数の READ 系 CDB から方式を選び、sector を順次保存する。エラー無視、再試行、burst error scan、速度指定がある。
4. single-session は `.img + .cue` を生成する。multi-session は main channel と subchannel を読み、`.img + .sub + metadata` を生成し、必要に応じて `.pre` も生成する。
5. 書込み時は CUE を MMC cue sheet へ変換し、ドライブ能力に応じて SAO 2048、RAW+16、RAW+96、packed RAW+96 を選ぶ。BurnProof、test write、OPC、buffering、eject を設定できる。
6. 複製は「一時イメージ作成 → メディア交換 → 書込み → 任意で一時ファイル削除」の連結処理。

## Mac 版で守る境界

- `Reference/` は仕様調査用の原典として扱い、明示的な依頼なしに動作変更・整形・文字コード変換をしない。新実装は `Reference/` の外に置く。
- Windows API/MFC/ASPI/SPTI を逐語移植しない。最低でも **UI、ユースケース、CD domain/format、device transport** を分離し、Mac のデバイスアクセスは transport interface の実装として閉じ込める。
- MMC command の成功可否は OS、USB bridge、ドライブ firmware に依存する。起動時または初回利用時に能力を検出し、未対応機能を UI で無効化する。RAW、subchannel、書込み、消去を全ドライブで可能だと仮定しない。
- 参照コードには Win32 `HANDLE`、`CreateThread`、`TerminateThread`、UI への直接 `PostMessage`、32-bit pointer cast、固定長バッファがある。これらは設計意図だけを参照し、安全な cancellation、所有権、64-bit 型、境界検査へ置き換える。
- 読取りと解析は可能な限り非破壊にする。書込み、blank/erase、tray 操作は明示的な対象確認・キャンセル・進捗・エラー報告を備える。
- domain/format 層は実ドライブなしで検証できるようにする。MSF/LBA、CUE round-trip、2352/2048 sector 変換、WAV header、EDC/ECC、subchannel interleave を fixture と unit test で固定する。
- ログには MMC opcode、LBA/MSF、transfer length、SCSI status と SK/ASC/ASCQ を残せる設計にする。ただしユーザーのファイルパスなどを不用意に診断ログへ含めない。

## ライセンス上の制約

`Reference/cdm270-src/cdm-license.txt` は Copyright 2003, Y.Kanechika。改変の有無を問わず、ソース/バイナリの再配布には著作権表示・条件・免責の保持が必要で、物理的な配布コストを超える対価の要求および商業利用を禁止している。

参照コードをコピー、翻案、リンク、再配布する変更ではこの制約を必ず考慮する。商用化やライセンス互換性が必要な場合は、参照実装のコードを取り込まず、公開仕様と独自テストに基づく clean-room 実装を優先し、必要に応じて専門家へ確認する。
