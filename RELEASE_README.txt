CDM for Mac 0.6.0 (Build 10)
================================

CD Manipulator 2.70 Finalを参考にmacOS向けに再設計した、非商用のCDツールです。
このバージョンは開発中の実験的リリースです。

必要環境
--------

- macOS 13以降
- Intel MacまたはApple Silicon Mac
- CD対応の内蔵またはUSB光学ドライブ

インストールと初回起動
----------------------

1. ZIPを展開します。
2. 「CDM for Mac.app」を必要に応じてアプリケーションフォルダへ移動します。
3. 初回はアプリをcontrol-click（右クリック）し、「開く」を選択します。
4. 表示された確認画面でも「開く」を選択します。

この配布物はDeveloper ID署名及びAppleのnotarizationを行っていません。
通常のダブルクリックでは、開発元を確認できないという理由でmacOSに起動を
拒否される場合があります。

重要な注意
----------

- App Sandboxは無効です。raw CD sectorを/dev/rdiskNから読み取るために必要です。
- CD書込み、追記及びCD-RW消去は実際のメディアを変更します。
- 書込み系機能はドライブ、USB bridge、firmware及びメディアに依存します。
- 重要なディスクや唯一のコピーを使って試験しないでください。
- Apple Silicon版はUniversal binaryへ収録済みですが、現時点では実機受入試験が
  完了していません。

ライセンス
----------

非商用利用及び非商用再配布に限定されます。詳細は同梱のLICENSE及び
ACKNOWLEDGEMENTS.txtを確認してください。

