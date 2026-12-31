# 供其他脚本 source。用本机生成的证书签名，每次打包后系统仍认作同一个应用，不用重新授权。
# 证书不受 Apple 信任，不能代替 Developer ID：下载后首次打开时仍会被系统拦截。
# 应用内更新要求新旧版本用同一张证书签名，所以发布过版本后要一直保留这张证书。
# 证书放在单独的钥匙串里，不改动登录钥匙串和系统的信任设置。删除这个文件夹后会重新生成，
# 但已经安装的旧版本将无法更新
signing_dir="$HOME/Library/Application Support/Tiquota Signing"

create_signing_identity() (
  set -euo pipefail
  umask 077
  work="$(mktemp -d)"
  trap 'rm -rf "$work"' EXIT
  mkdir "$signing_dir"
  # 中途失败时清理这次创建的内容，下次可以重新生成
  trap 'rm -rf "$work"; if [[ ! -s "$signing_dir/identity" ]]; then rm -rf "$signing_dir"; fi' EXIT
  password="$(/usr/bin/openssl rand -hex 16)"
  cat > "$work/config" <<'CONFIG'
[req]
distinguished_name = name
x509_extensions = extensions
prompt = no
[name]
CN = Tiquota Local Signing
[extensions]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
CONFIG
  /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 7300 -config "$work/config" \
    -keyout "$work/key.pem" -out "$work/cert.pem" 2>/dev/null
  /usr/bin/openssl pkcs12 -export -inkey "$work/key.pem" -in "$work/cert.pem" -out "$work/identity.p12" -passout "pass:$password"
  keychain="$signing_dir/signing.keychain-db"
  security create-keychain -p "$password" "$keychain"
  security set-keychain-settings "$keychain"
  security import "$work/identity.p12" -k "$keychain" -P "$password" -T /usr/bin/codesign >/dev/null
  # 允许 codesign 直接使用私钥，否则每次签名都会弹窗
  security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$keychain" >/dev/null
  echo "$password" > "$signing_dir/password"
  # 最后写入，有这个文件才说明已经全部完成
  /usr/bin/openssl x509 -in "$work/cert.pem" -noout -fingerprint -sha1 | cut -d= -f2 | tr -d : > "$work/identity"
  mv "$work/identity" "$signing_dir/identity"
)

# 参数：应用的路径
sign_app() {
  if [[ ! -e "$signing_dir" ]]; then
    echo "首次打包，正在生成本地签名证书" >&2
    create_signing_identity
  fi
  local file
  for file in identity password signing.keychain-db; do
    if [[ ! -s "$signing_dir/$file" ]]; then
      # 换证书后系统会当成另一个应用，旧版本也无法更新，所以不自动重新生成
      echo "签名证书缺少 ${file}。可以删除这个文件夹，重新生成证书：$signing_dir" >&2
      return 1
    fi
  done
  security unlock-keychain -p "$(cat "$signing_dir/password")" "$signing_dir/signing.keychain-db"
  codesign --force --sign "$(cat "$signing_dir/identity")" --keychain "$signing_dir/signing.keychain-db" "$1"
  codesign --verify --strict "$1"
}
