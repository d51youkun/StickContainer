# StickContainer

iOSアプリを実際にインストールせずに実行できるコンテナアプリです。上流 LiveContainer の beta（nightly）を土台に全面リビルドしたもので、**iPad最適化・完全日本語**、そして **署名できる内蔵ストア「StickStore」と JIT 有効化アプリ「StikDebug」をコンテナ内に内蔵**しています。署名・リフレッシュ・IPAインストール・JIT有効化まで、この1つで完結します。

- 現在のバージョン: **9.5.8**（rebuild ブランチ）
- 対応: iPad / iPhone（iPad Pro M5 で開発・確認）

## 主な機能

### コンテナ（ホスト）
- IPA を取り込んで、iOS にインストールせずにそのまま実行（上流 LiveContainer の機能をすべて搭載）
- 複数コンテナ対応（本体を含めて最大3つ：StickContainer / StickContainer2 / StickContainer3）
- アプリ一覧の上部に「システムアプリ」セクション（StickStore と StikDebug を常駐表示）。長押しで「ホーム画面に追加」「設定・調整」も使えます（ゲストアプリも長押しメニューからホーム画面追加・設定が使えます）
- 本体の設定から Apple ID でログインして、JIT なしモード用証明書を本体自身で用意できます（「StickStoreから証明書をインポート」も併用可能）
- ゲストアプリのローカル通知をホスト名義で肩代わり表示（タイトルにゲスト名を表示）
- UI は Liquid Glass マテリアル、テーマカラーは青がデフォルト
- 表示名はすべて「StickContainer」に統一（上流の LiveContainer 表記は en/ja ともに置換済み）

### 内蔵ストア「StickStore」
- Apple ID サインイン（AltStore 方式：リモート anisette サーバー経由の GSA 認証、2ファクタ認証対応）
- **アカウントタブ**：複数 Apple ID の保存・切り替え、登録済み App ID の一覧確認と削除。アカウントは本体と共有され、どちらでログイン・切り替えしても反映されます
- ソース（AltStore 形式）からのアプリ取得・署名・インストール・リフレッシュ
- 「すべてのアプリをリフレッシュ」（ショートカットの App Intent からも実行可能）
- **証明書インポート署名**：E-Sign などで使っている .p12 ＋ .mobileprovision のペアを取り込んで署名できます（Apple ID 不要）。取り込んだペアはリフレッシュでも第一の署名ソースとして使われます
- 他ツールでインストールしたアプリの **取り込みリフレッシュ**（ソースとバンドルIDが一致するものを、ID を書き換えて上書き・登録）
- 開発者証明書の書き出し（.p12 の吸い出し）と、ホスト側の「StickStoreから証明書をインポート」（JIT なしモード用）
- 証明書はキーチェーンとファイルミラーの二重保存。用意に失敗した場合は理由を設定画面に表示します
- 本体のインストール証明書は通常の証明書再作成では失効しません。入れ替える場合はStickStore設定の「移行する」で、失効→新規作成→本体再インストールまで一括で行います
- **証明書不一致からの復旧（9.5.3／9.5.4）**：本体プロファイル証明書と現在の証明書が不一致でStickStoreが起動直後に終了する場合でも、本体設定 → Apple ID の「復旧」から、StickStoreを開かずに現在の証明書で本体を入れ直せます。外部インストーラで保存済み証明書が失効し、インストール証明書だけが登録済みの場合も、「移行して復旧」で接続・最新版取得を確認してから証明書の作り直しと本体の入れ直しまで一括で行えます。現在の証明書（.p12）とプロファイルの書き出し（外部インストーラ用）も同じ画面からできます
- **StickStoreセーフモード（9.5.2）**：前回起動が途中で終了していた場合、次回は自動処理（デバイス接続・受信トレイ・ソース更新・証明書確認）を止めたセーフモードで起動し、各処理を手動で1つずつ実行できます。落ちたステップは本体側（システムアプリ設定・Apple ID画面）でも確認でき、証明書不一致の状態でStickStoreを開こうとすると事前に警告が出ます

### 内蔵 StikDebug（JIT）
- ゲストアプリの JIT 有効化（ペアリングファイル＋ローカル VPN トンネル経由）
- 一度 JIT 起動したアプリは次回から自動で JIT 有効化（設定で確認シートの省略も可能）
- JIT スクリプトの保存先は「ファイル > StickContainer > JIT」
- ペアリングファイルはホストが保持し、StickStore と StikDebug で共有して使い回します（「LL Pair: 開発者モード」で作ったファイルも取り込み可能）

### ショートカット
- App Intent「すべてのアプリをリフレッシュ」を同梱
- 自動化ショートカット（VPN接続 → 全リフレッシュ → VPN切断）は、ストア／ホストの設定にあるボタンから追加できます（署名済み .shortcut が配布できない環境では、ショートカットアプリで App Intent を組み立ててください）

## ソース（StickContainer 自身の更新用）

内蔵ストア StickStore にこのソースを追加すると、StickContainer の新しいバージョンへそのまま更新できます。

**[AltStoreにソースを追加する](altstore://source?url=https://github.com/d51youkun/StickContainer/releases/download/nightly/apps_altcontainerplus.json)**（iPhone / iPadでタップ）

**[SideStoreにソースを追加する](sidestore://source?url=https://github.com/d51youkun/StickContainer/releases/download/nightly/apps_altcontainerplus.json)**

手動で追加する場合はこの URL をコピーしてください：

```
https://github.com/d51youkun/StickContainer/releases/download/nightly/apps_altcontainerplus.json
```

### E-Sign用ソース

E-Sign からもインストール・リフレッシュできます。E-Sign の **App Source** を開いて **+** を押し、下の URL を貼り付けて追加してください：

```
https://github.com/d51youkun/StickContainer/releases/download/nightly/apps_esign.json
```

## ターミナルでインストール（a-Shell）

AppleJr の E-Sign と同じ方式です。LocalDevVPN に接続してから、a-Shell で次のコマンドを実行してください：

```
curl -fsSL https://github.com/d51youkun/StickContainer/releases/download/nightly/install.sh | sh
```

コマンドが最新版 IPA をダウンロードして、セットアップ画面（ウィザード）を開きます：

```
https://stickcontainer-setup.by-youhei.workers.dev/setup/
```

あとは画面の案内に沿って進むだけです（Pair → Account → Sign → Install）。ペアリングは設定のデベロッパモードのところで作成し、StickStore へ自動で引き継がれます。KSign などで入れた証明書パッケージ（ZIP）がある場合は、StickStore の設定から取り込んで署名に使えます。

## 制限事項

- ゲストアプリ宛のプッシュ通知（APNs）と、ゲストアプリのウィジェットは、仕組み上使えません（ローカル通知はホストが肩代わり表示します）
- 無料の Apple ID では App ID の登録上限（7日で10件）など、Apple 側の仕様による制限があります
- 内蔵ストア自身のアップデートは、ストア内からは行えません（ソース経由で StickContainer 本体を更新してください）

## 旧ラインについて

このリポジトリは以前 **AltContainerPlus** という名前で、LiveContainerPlus を土台にした累積パッチ方式（〜7.10.0、main ブランチ）で開発していました。8.0.0 からは上流 LiveContainer beta を土台に全面リビルドした現行ライン（rebuild ブランチ）に切り替え、2026-12-05 にリポジトリ名も **StickContainer** に変更しました。旧ラインはフォールバックとして残しています。

## ビルド

GitHub Actions（`build-rebuild.yml`、Xcode 27）が未署名 IPA をビルドし、`rebuild-<バージョン>` の正式Release（prereleaseではない）として公開します。リリース時にソース JSON（nightly アセット）は自動で最新版に更新されます。

### Macでローカルビルド＋公開（1コマンド）

Mac（Xcode 26以上、CI と揃えるなら 27.2 推奨）があれば、ビルドから GitHub リリース公開まで1コマンドで完結します。git 操作はスクリプトが全部やります。

```sh
curl -fsSL https://raw.githubusercontent.com/d51youkun/StickContainer/rebuild/scripts/build_and_release.sh | bash
```

- やること：`~/StickContainer` が無ければ clone、あれば rebuild ブランチを最新に pull → CI と同じ工程で未署名 IPA をビルド → タグ `rebuild-<バージョン>` の正式Releaseを作成（既存ならアセット差し替え）して IPA を添付 → ソース JSON を更新して nightly アセットへ再アップロード（StickStore のソースから新版が見える状態になります）。チェックアウト先は環境変数 `STICKCONTAINER_DIR` で変更できます。
- 公開には GitHub CLI（`gh`）を使います。初回だけ `brew install gh` と `gh auth login` が必要です（未導入・未認証の場合はスクリプトが案内を表示して止まります）。
- ビルド工程は CI と同一です：上流 LiveContainer（nightly ピン留め）の取得 → パッチ適用とオーバーレイ配置 → AltSign・内蔵ストアのビルド → ホストのアーカイブ → 未署名 IPA のパッケージング。XcodeGen が無ければ Homebrew 経由で自動取得します。
- Apple ID でサインイン済みの Mac では、リフレッシュ用ショートカット（`.shortcut`）の署名も試みます。失敗しても本体のビルド・公開は成功扱いになります。
- 公開せずビルドだけしたい場合は、チェックアウト先で `bash scripts/build_local.sh` を実行してください。成果物は `.local-build/out/StickContainer.ipa` と `StickContainer-Lite.ipa`（未署名）です。

## ライセンス

AGPL-3.0（上流の LiveContainer を継承）
