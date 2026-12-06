#!/usr/bin/env bash
#
# build_local.sh — StickContainer を Mac でローカルビルドする
#
# GitHub Actions の .github/workflows/build-rebuild.yml（build
# ジョブ）と同一の工程を再現します:
#   1. 上流 LiveContainer（nightly ピン留め）を取得
#   2. パッチ適用 + オーバーレイ + アイコン + xcstrings マージ
#   3. ストア依存（StikDebug の idevice / AltSign）を取得
#   4. AltSign を静的フレームワークとしてビルド
#   5. 内蔵ストア（StickStore）を XcodeGen + xcodebuild でビルド
#   6. 上流の依存準備 + ホストをアーカイブ
#   7. 未署名 IPA へパッケージング
#   8. （任意）リフレッシュ用 .shortcut の署名
#
# 成果物は .local-build/out/ に StickContainer.ipa と
# StickContainer-Lite.ipa ができます（未署名）。
# このスクリプト自体は公開を行いません。ビルドから GitHub
# リリース公開・ソース JSON 更新まで1コマンドで済ませたい
# 場合は scripts/build_and_release.sh を使ってください。
#
# 使い方:
#   git clone https://github.com/d51youkun/StickContainer.git -b rebuild
#   cd StickContainer
#   bash scripts/build_local.sh
#
# 作業ディレクトリは .local-build/（環境変数 LOCAL_BUILD_DIR
# で変更可）。storeapp/Vendor/ と storeapp/StoreApp.xcodeproj
# は CI と同様にリポジトリ内へ生成されます。
#
set -euo pipefail

UPSTREAM_COMMIT="f7965ef83fe281f008de180c2ac4a90f093451f9"
STIKDEBUG_COMMIT="63713ea2100660dc7066ee0e8d962858026f97aa"
ALTSIGN_COMMIT="1c44cfdcafc1ef301c9a0a20a96be0983bb5a003"
MIN_XCODE_MAJOR=26
RECOMMENDED_XCODE="27.2"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
WORK_DIR="${LOCAL_BUILD_DIR:-$REPO_ROOT/.local-build}"
UPSTREAM_DIR="$WORK_DIR/upstream"
TMP_DIR="$WORK_DIR/tmp"
LOG_DIR="$WORK_DIR/logs"
OUT_DIR="$WORK_DIR/out"
mkdir -p "$TMP_DIR" "$LOG_DIR" "$OUT_DIR"

step() { printf '\n=== %s ===\n' "$1"; }
die() { printf 'エラー: %s\n' "$1" >&2; exit 1; }

# CI と同じく、失敗時はログの末尾と error: 行を表示して止める。
run_logged() {
    local log="$1"
    shift
    set +e
    "$@" > "$log" 2>&1
    local code=$?
    set -e
    tail -n 40 "$log"
    if [ "$code" -ne 0 ]; then
        grep -n "error:" "$log" | head -n 40 || true
        die "失敗しました（終了コード $code）。ログ: $log"
    fi
}

# ----------------------------------------------------------------
step "前提チェック"
# ----------------------------------------------------------------
[ "$(uname -s)" = "Darwin" ] || die "このスクリプトは macOS 専用です。"
command -v xcodebuild >/dev/null 2>&1 || die "xcodebuild が見つかりません。Xcode をインストールしてください。"

XCODE_VERSION_OUTPUT="$(xcodebuild -version)"
XCODE_VERSION_LINE="${XCODE_VERSION_OUTPUT%%$'\n'*}"
XCODE_VERSION="${XCODE_VERSION_LINE#Xcode }"
XCODE_MAJOR="${XCODE_VERSION%%.*}"
echo "Xcode: $XCODE_VERSION"
case "$XCODE_MAJOR" in
    ''|*[!0-9]*) die "Xcode のバージョンを判定できませんでした: $XCODE_VERSION_LINE" ;;
esac
if [ "$XCODE_MAJOR" -lt "$MIN_XCODE_MAJOR" ]; then
    die "Xcode $MIN_XCODE_MAJOR 以上が必要です（現在: $XCODE_VERSION）。内蔵ストアは iOS 26 SDK（Liquid Glass）を使うため、古い Xcode ではビルドできません。App Store から最新版へ更新してください。"
fi
if [ "$XCODE_VERSION" != "$RECOMMENDED_XCODE" ]; then
    echo "注意: CI は Xcode $RECOMMENDED_XCODE でビルドしています。バージョンが違うと結果が異なる場合があります。"
fi

for tool in git curl unzip python3; do
    command -v "$tool" >/dev/null 2>&1 || die "$tool が見つかりません。Xcode Command Line Tools（xcode-select --install）を確認してください。"
done

if ! command -v xcodegen >/dev/null 2>&1; then
    if command -v brew >/dev/null 2>&1; then
        echo "XcodeGen が無いため Homebrew でインストールします…"
        brew install xcodegen
    else
        die "XcodeGen が必要です。Homebrew を入れて 'brew install xcodegen' を実行するか、https://github.com/yonaskolb/XcodeGen からインストールしてください。"
    fi
fi

# ----------------------------------------------------------------
step "上流 LiveContainer の取得（nightly ピン留め）"
# ----------------------------------------------------------------
if [ -d "$UPSTREAM_DIR/.git" ]; then
    # 再実行時: 前回のパッチ・生成物を落としてから当て直す。
    git -C "$UPSTREAM_DIR" fetch origin
    git -C "$UPSTREAM_DIR" checkout "$UPSTREAM_COMMIT"
    git -C "$UPSTREAM_DIR" reset --hard
    git -C "$UPSTREAM_DIR" clean -fd
    git -C "$UPSTREAM_DIR" submodule update --init --recursive
else
    git clone https://github.com/LiveContainer/LiveContainer.git "$UPSTREAM_DIR"
    git -C "$UPSTREAM_DIR" checkout "$UPSTREAM_COMMIT"
    git -C "$UPSTREAM_DIR" submodule update --init --recursive
fi

# ----------------------------------------------------------------
step "パッチ適用とオーバーレイ配置"
# ----------------------------------------------------------------
cd "$UPSTREAM_DIR"
git apply "$REPO_ROOT/patches/0001-altcontainerplus-core.patch"
git apply "$REPO_ROOT/patches/0002-jit-auto.patch"
git apply "$REPO_ROOT/patches/0003-phase5.patch"
git apply "$REPO_ROOT/patches/0004-phase6.patch"
git apply "$REPO_ROOT/patches/0005-phase7.patch"
git apply "$REPO_ROOT/patches/0006-phase8.patch"
git apply "$REPO_ROOT/patches/0007-phase9.patch"
git apply "$REPO_ROOT/patches/0008-phase10.patch"
git apply "$REPO_ROOT/patches/0009-phase11.patch"
git apply "$REPO_ROOT/patches/0010-phase12.patch"
git apply "$REPO_ROOT/patches/0011-phase13.patch"
git apply "$REPO_ROOT/patches/0012-phase14.patch"
git apply "$REPO_ROOT/patches/0013-phase15.patch"
git apply "$REPO_ROOT/patches/0014-phase16.patch"
cp "$REPO_ROOT/overlay/LiveContainerSwiftUI/Utilities/LCPairingFileSync.swift" LiveContainerSwiftUI/Utilities/
cp "$REPO_ROOT/overlay/LiveContainerSwiftUI/Utilities/ACPJITScriptStore.swift" LiveContainerSwiftUI/Utilities/
cp "$REPO_ROOT/overlay/LiveContainerSwiftUI/Utilities/StickContainerIntents.swift" LiveContainerSwiftUI/Utilities/
cp "$REPO_ROOT/overlay/LiveContainerSwiftUI/Utilities/ACPGuestNotificationSupport.swift" LiveContainerSwiftUI/Utilities/
cp "$REPO_ROOT/overlay/LiveContainerSwiftUI/Models/BuiltInStikDebugAppInfo.swift" LiveContainerSwiftUI/Models/
cp "$REPO_ROOT/overlay/LiveContainerSwiftUI/Models/BuiltInStoreAppInfo.swift" LiveContainerSwiftUI/Models/
cp "$REPO_ROOT/overlay/LiveContainerSwiftUI/Views/Settings/HostAccountSettingsView.swift" LiveContainerSwiftUI/Views/Settings/
cp "$REPO_ROOT/overlay/LiveContainerSwiftUI/Views/AppList/SystemAppSettingsView.swift" LiveContainerSwiftUI/Views/AppList/
cp "$REPO_ROOT/packaging/icons/AppIcon1024.png" Resources/Assets.xcassets/AppIcon.appiconset/AppIcon1024.png
cp "$REPO_ROOT/packaging/icons/AppIconDark1024.png" Resources/Assets.xcassets/AppIcon.appiconset/AppIconDark1024.png
cp "$REPO_ROOT/packaging/icons/AppIconDark1024 1.png" "Resources/Assets.xcassets/AppIcon.appiconset/AppIconDark1024 1.png"
cp "$REPO_ROOT/packaging/icons/AppIconGrey1024.png" Resources/Assets.xcassets/AppIconGrey.appiconset/AppIconGrey1024.png
cp "$REPO_ROOT/packaging/icons/AppIconGreyDark1024.png" Resources/Assets.xcassets/AppIconGrey.appiconset/AppIconGreyDark1024.png
cp "$REPO_ROOT/packaging/icons/AppIconGreyDark1024 1.png" "Resources/Assets.xcassets/AppIconGrey.appiconset/AppIconGreyDark1024 1.png"
python3 "$REPO_ROOT/scripts/merge_xcstrings.py" Resources/Localizable.xcstrings "$REPO_ROOT/scripts/add_xcstrings.json"

# ----------------------------------------------------------------
step "ストア依存の取得（idevice / AltSign）"
# ----------------------------------------------------------------
mkdir -p "$REPO_ROOT/storeapp/Vendor/idevice" "$REPO_ROOT/storeapp/Vendor/AltSignBuild"
echo "StikDebug の zip をダウンロードしています（大きいので数分かかります）…"
curl -fL --progress-bar "https://github.com/StikDebug/StikDebug/archive/$STIKDEBUG_COMMIT.zip" -o "$TMP_DIR/stik.zip"
rm -rf "$TMP_DIR/stik"
mkdir -p "$TMP_DIR/stik"
unzip -q "$TMP_DIR/stik.zip" -d "$TMP_DIR/stik"
cp "$TMP_DIR"/stik/StikDebug-*/StikDebug/idevice/idevice.h "$REPO_ROOT/storeapp/Vendor/idevice/"
cp "$TMP_DIR"/stik/StikDebug-*/StikDebug/idevice/libidevice_ffi.a "$REPO_ROOT/storeapp/Vendor/idevice/"
if [ -d "$TMP_DIR/altsign/.git" ]; then
    git -C "$TMP_DIR/altsign" fetch origin
    git -C "$TMP_DIR/altsign" checkout "$ALTSIGN_COMMIT"
else
    git clone https://github.com/rileytestut/AltSign.git "$TMP_DIR/altsign"
    git -C "$TMP_DIR/altsign" checkout "$ALTSIGN_COMMIT"
fi
git -C "$TMP_DIR/altsign" submodule update --init --recursive

# ----------------------------------------------------------------
step "AltSign のビルド（動的フレームワーク・1本化）"
# ----------------------------------------------------------------
run_logged "$LOG_DIR/altsign-build.log" xcodebuild build \
    -project "$TMP_DIR/altsign/AltSign.xcodeproj" \
    -scheme AltSign -sdk iphoneos -configuration Release \
    -destination 'generic/platform=iOS' \
    -derivedDataPath "$TMP_DIR/altsign-derived" \
    IPHONEOS_DEPLOYMENT_TARGET=15.0 CODE_SIGNING_ALLOWED=NO \
    'LD_RUNPATH_SEARCH_PATHS=$(inherited) @executable_path/Frameworks @loader_path/Frameworks @loader_path/..'
rm -rf "$REPO_ROOT/storeapp/Vendor/AltSignBuild/AltSign.framework"
cp -r "$TMP_DIR/altsign-derived/Build/Products/Release-iphoneos/AltSign.framework" "$REPO_ROOT/storeapp/Vendor/AltSignBuild/"
file "$REPO_ROOT/storeapp/Vendor/AltSignBuild/AltSign.framework/AltSign"

# 9.4.0: 本体側ログインのため、AltSign と共有アカウント
# ソースをホストへも組み込む（CI と同じ工程）。
mkdir -p "$UPSTREAM_DIR/Vendor/AltSignBuild"
rm -rf "$UPSTREAM_DIR/Vendor/AltSignBuild/AltSign.framework"
cp -r "$REPO_ROOT/storeapp/Vendor/AltSignBuild/AltSign.framework" "$UPSTREAM_DIR/Vendor/AltSignBuild/"
for f in AccountStore AnisetteClient Keychain CertMirror InstallIdentity SharedAccountStorage CrashRecorder; do
    cp "$REPO_ROOT/storeapp/Sources/$f.swift" "$UPSTREAM_DIR/LiveContainerSwiftUI/Utilities/"
done
# 9.6.3: クラッシュ記録の早期組み込み用 C コンストラクタも
# ホストへコピーする（CI と同じ工程）。
cp "$REPO_ROOT/storeapp/Sources/CrashRecorderBootstrap.c" "$UPSTREAM_DIR/LiveContainerSwiftUI/Utilities/"
cp "$TMP_DIR/altsign/AltSign/Resources/apple.pem" "$REPO_ROOT/packaging/apple.pem"
cp "$TMP_DIR/altsign/AltSign/Resources/apple.pem" "$UPSTREAM_DIR/LiveContainerSwiftUI/apple.pem"
# 9.4.2: AltSign は動的フレームワークを本体アプリに1本だけ同梱する
# （ホストとストアの静的リンク重複＝クラス/OpenSSL二重登録を解消）。
# 9.4.3: 動的 AltSign が依存する自前の openssl.framework（小文字、
# OpenSSL 1.0.2系）も必ず同梱する。9.4.2 はこれを欠き、上流の
# OpenSSL.framework 3.6系に解決されてシンボル不足で起動即クラッシュした。
rm -rf "$REPO_ROOT/packaging/AltSign.framework"
cp -r "$REPO_ROOT/storeapp/Vendor/AltSignBuild/AltSign.framework" "$REPO_ROOT/packaging/AltSign.framework"
cp "$TMP_DIR/altsign/AltSign/Resources/apple.pem" "$REPO_ROOT/packaging/AltSign.framework/apple.pem"
if [ ! -d "$TMP_DIR/altsign-derived/Build/Products/Release-iphoneos/openssl.framework" ]; then
    echo "エラー: AltSign のビルド成果物に openssl.framework がありません" >&2
    exit 1
fi
rm -rf "$REPO_ROOT/packaging/openssl.framework"
cp -r "$TMP_DIR/altsign-derived/Build/Products/Release-iphoneos/openssl.framework" "$REPO_ROOT/packaging/openssl.framework"
file "$REPO_ROOT/packaging/openssl.framework/openssl"

# ----------------------------------------------------------------
step "現代 ldid の取得（LdidSigner 用、9.4.8）"
# ----------------------------------------------------------------
# リフレッシュ署名は ALTSigner（2020年製 ldid: SHA-1 主
# CodeDirectory・DER エンタイトルメント無し。iOS 27.3 の
# installd に 0xe8008029 で弾かれる）から、現行 ldid
# （SideStore/ldid）を使う LdidSigner へ移行しました。
bash "$REPO_ROOT/scripts/fetch_ldid.sh" "$REPO_ROOT/storeapp" "$TMP_DIR/altsign-derived/Build/Products/Release-iphoneos" "$TMP_DIR/altsign"

# ----------------------------------------------------------------
step "内蔵ストア（StickStore）のビルド"
# ----------------------------------------------------------------
cd "$REPO_ROOT/storeapp"
xcodegen generate
run_logged "$LOG_DIR/store-build.log" xcodebuild build \
    -project StoreApp.xcodeproj -scheme StoreApp \
    -sdk iphoneos -configuration Release \
    -destination 'generic/platform=iOS' \
    -derivedDataPath "$TMP_DIR/store-derived" \
    CODE_SIGNING_ALLOWED=NO
STORE_APP_PATH="$TMP_DIR/store-derived/Build/Products/Release-iphoneos/StoreApp.app"
cp "$TMP_DIR/altsign/AltSign/Resources/apple.pem" "$STORE_APP_PATH/apple.pem"
# AltSign はストアへ埋め込まない（本体アプリ側の1本を
# @executable_path/Frameworks 経由で共有する。9.4.2）。
ls -la "$STORE_APP_PATH"

# ----------------------------------------------------------------
step "ホスト依存の準備"
# ----------------------------------------------------------------
cd "$UPSTREAM_DIR"
sh .github/prepare_dependencies.sh

# ----------------------------------------------------------------
step "ホストのアーカイブ"
# ----------------------------------------------------------------
run_logged "$LOG_DIR/archive-build.log" xcodebuild archive \
    -archivePath "$WORK_DIR/archive" \
    -scheme LiveContainer -project LiveContainer.xcodeproj \
    -sdk iphoneos -arch arm64 -configuration Release

# ----------------------------------------------------------------
step "未署名 IPA のパッケージング"
# ----------------------------------------------------------------
bash "$REPO_ROOT/packaging/build_package.sh" "$WORK_DIR/archive.xcarchive" "$REPO_ROOT/packaging" "$STORE_APP_PATH" "$OUT_DIR"
# 9.4.3: 動的リンクの整合チェック（9.4.2 の起動即クラッシュ再発防止）
python3 "$REPO_ROOT/scripts/verify_ipa_links.py" "$OUT_DIR/StickContainer.ipa"
python3 "$REPO_ROOT/scripts/verify_ipa_links.py" "$OUT_DIR/StickContainer-Lite.ipa"

# ----------------------------------------------------------------
step "リフレッシュ用ショートカットの署名（任意）"
# ----------------------------------------------------------------
# Apple ID でサインイン済みの Mac では `shortcuts sign` で
# 署名でき、アプリ内の「ショートカットを追加」導線で使えます。
# 失敗しても本体ビルドは成功扱いにします（CI でも任意扱い）。
SHORTCUT_OUT="$OUT_DIR/StickContainer-Refresh.shortcut"
if command -v shortcuts >/dev/null 2>&1; then
    plutil -convert binary1 -o "$TMP_DIR/StickContainer-Refresh.shortcut" "$REPO_ROOT/scripts/refresh-shortcut.plist"
    if shortcuts sign --mode anyone --input "$TMP_DIR/StickContainer-Refresh.shortcut" --output "$SHORTCUT_OUT"; then
        echo "ショートカットを署名しました: $SHORTCUT_OUT"
    else
        echo "注意: shortcuts sign に失敗しました（Apple ID でサインインした Mac が必要です）。本体のビルドは成功扱いにします。"
        rm -f "$SHORTCUT_OUT"
    fi
else
    echo "shortcuts コマンドが無いためスキップしました（本体のビルドには影響しません）。"
fi

# ----------------------------------------------------------------
step "完了"
# ----------------------------------------------------------------
VERSION="$(grep -o 'CFBundleShortVersionString [0-9.]*' "$REPO_ROOT/packaging/build_package.sh" | head -n 1 | awk '{print $2}')"
echo "StickContainer ${VERSION} の未署名 IPA ができました:"
ls -la "$OUT_DIR/StickContainer.ipa" "$OUT_DIR/StickContainer-Lite.ipa"
echo ""
echo "インストールは E-Sign / iLoader / StickStore などで署名してください。"
echo "GitHub リリースへの公開まで行う場合は scripts/build_and_release.sh を使ってください。"
