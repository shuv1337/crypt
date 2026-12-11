#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export CRYPT_RELEASE_VERSION=0.0.0-dev-23-shuv CRYPT_BUILD_NUMBER=23
export CRYPT_RELEASE_COMMIT=16643975afb67537a38a413829c92cdc1ccc5e37
export CRYPT_CHAT_MODEL=openai/gpt-6.2-sol-ultrafast
case "${1:-native}" in
  native) cargo build --release --locked --no-default-features -p inbox-desktop -p inboxctl -j 16 ;;
  web) CARGO_BUILD_JOBS=10 scripts/web-build.sh --package ;;
  test) shift; cargo test --locked --release "$@" ;;
esac
