# GitHub初回公開手順

## 1. 公開前の確認

- ルートの`LICENSE`を読み、非商用条件で公開することを確認する。
- GitHubのリポジトリ名を決める。例：`cdm-for-mac`
- 公開リポジトリは検索・閲覧可能であり、URLを告知しなくても完全には非公開にならない点を確認する。

## 2. GitHubで空のリポジトリを作る

GitHubの「New repository」からリポジトリを作成する。

- Visibility：一般公開する場合は`Public`
- Add a README file：選択しない
- Add .gitignore：選択しない
- Choose a license：選択しない

README、`.gitignore`、`LICENSE`はローカル側に用意済みである。

## 3. 最初のコミットとpush

Terminalでこのプロジェクトフォルダへ移動し、次を実行する。`YOUR_ACCOUNT`は自分のGitHubアカウント名へ置き換える。

このMacではGitのコミット作成者がまだ設定されていないため、最初に自分の表示名とメールアドレスを設定する。メールアドレスを公開したくない場合は、GitHubの「Settings」→「Emails」に表示される`noreply`アドレスを使用する。

```sh
git config --global user.name "YOUR_NAME"
git config --global user.email "YOUR_GITHUB_NOREPLY_EMAIL"
```

続けて最初のコミットを作る。

```sh
git add .
git status
git commit -m "Initial public release 0.6.0"
git remote add origin https://github.com/YOUR_ACCOUNT/cdm-for-mac.git
git push -u origin main
```

`git status`では`DerivedData/`、`dist/`、`.DS_Store`が追加対象に表示されないことを確認する。
GitHub CLIはこのMacに入っていないため、最初のpush時はGit Credential Manager、ブラウザ認証、またはPersonal Access Tokenの案内に従う。

## 4. Release用ファイルを作る

```sh
./Scripts/package_release.sh
```

次の2ファイルが`dist/`へ生成される。

- `CDM-for-Mac-0.6.0.zip`
- `CDM-for-Mac-0.6.0.zip.sha256`

## 5. タグをpushする

```sh
git tag -a v0.6.0 -m "CDM for Mac 0.6.0"
git push origin v0.6.0
```

## 6. GitHub Releaseを作る

GitHubのリポジトリ画面で「Releases」→「Draft a new release」を開く。

- Tag：`v0.6.0`
- Release title：`CDM for Mac 0.6.0`
- Description：`RELEASE_NOTES_0.6.0.md`の内容を貼り付ける
- Assets：`dist/`のZIPとSHA-256ファイルを添付する
- `Set as a pre-release`：初回は有効を推奨

内容を確認して「Publish release」を押す。

## 7. 公開後の確認

Releaseから自分でZIPとSHA-256をダウンロードし、次を確認する。

```sh
shasum -a 256 -c CDM-for-Mac-0.6.0.zip.sha256
```

- ZIPが正常に展開できる
- `CDM for Mac.app`、`LICENSE`、`README.txt`、`ACKNOWLEDGEMENTS.txt`が入っている
- 初回起動の右クリック→「開く」手順が機能する
- 可能なら別のIntel Mac及びApple Silicon Macでも起動を確認する
