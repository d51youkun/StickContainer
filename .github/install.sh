#!/bin/sh
# StickContainer command installer for a-Shell (9.9.0).
#
#   curl -fsSL https://github.com/d51youkun/StickContainer/releases/download/nightly/install.sh | sh
#
# AppleJr E-Sign style: run one command in a-Shell, then follow the
# setup wizard (Pair -> Account -> Sign -> Install) in the browser.
# This script only downloads the newest StickContainer IPA onto the
# device and opens the wizard page; pairing, signing and installing
# are done inside StickStore / your signer app, exactly as the
# wizard explains. The release job re-uploads this file to the
# nightly release assets on every release, so the command above
# always fetches the current version.
set -u

REPO="d51youkun/StickContainer"
WIZARD_URL="https://stickcontainer-setup.by-youhei.workers.dev/setup/"
IPA_NAME="StickContainer.ipa"

echo "=== StickContainer セットアップ ==="
echo ""

# --- Resolve the newest release's IPA URL -------------------------
# Prefer the GitHub API (always points at the newest rebuild-*
# release). Fall back to the nightly source JSON, which the release
# job keeps pointing at the newest release.
DOWNLOAD_URL=""
API_URL="https://api.github.com/repos/$REPO/releases/latest"
echo "最新バージョンを確認しています..."
if command -v curl >/dev/null 2>&1; then
  DOWNLOAD_URL=$(curl -fsSL "$API_URL" 2>/dev/null | grep -o "https://[^\"]*/$IPA_NAME" | head -n 1)
fi
if [ -z "$DOWNLOAD_URL" ]; then
  SOURCE_URL="https://github.com/$REPO/releases/download/nightly/apps_altcontainerplus.json"
  DOWNLOAD_URL=$(curl -fsSL "$SOURCE_URL" 2>/dev/null | grep -o "https://[^\"]*/$IPA_NAME" | head -n 1)
fi

# --- Download the IPA ---------------------------------------------
if [ -n "$DOWNLOAD_URL" ]; then
  echo "ダウンロード中: $DOWNLOAD_URL"
  if curl -fL --progress-bar -o "$IPA_NAME" "$DOWNLOAD_URL"; then
    SIZE=$(ls -l "$IPA_NAME" 2>/dev/null | awk '{print $5}')
    echo "ダウンロード完了: $IPA_NAME ($SIZE バイト)"
    echo "保存先: $(pwd)/$IPA_NAME"
  else
    echo "ダウンロードに失敗しました。Wi-Fi / LocalDevVPN の接続を確認して、もう一度実行してください。"
  fi
else
  echo "最新バージョンの情報を取得できませんでした。接続を確認して、もう一度実行してください。"
fi

echo ""
echo "次はセットアップ画面で、ペアリング → サインイン → 署名 → インストールを進めてください："
echo "$WIZARD_URL"
echo ""

# --- Open the wizard ------------------------------------------------
# a-Shell's `open` hands the URL to the system (in-app browser).
# If that fails, the URL above stays on screen to open manually.
if command -v open >/dev/null 2>&1; then
  open "$WIZARD_URL" || echo "自動で開けませんでした。上の URL をブラウザで開いてください。"
else
  echo "上の URL をブラウザで開いてください。"
fi
