#!/bin/bash

set -xeuo pipefail

REV=v4.0.1

IMMICH_PATH=/var/lib/immich
APP=$IMMICH_PATH/app

if ! command -v pnpm >/dev/null 2>&1; then
  echo "pnpm is not activated, please follow README's Node.js setup"
  exit 1
fi

# immich-server uses JavaScript APIs that are not available in older Node.js
NODE_TARGET_VERSION=26
if [ "$(node -p 'parseInt(process.versions.node)')" -lt "$NODE_TARGET_VERSION" ]; then
  echo "Node.js v$NODE_TARGET_VERSION or higher is required, but $(node -v) is installed"
  exit 1
fi

# immich-server links against the system's libvips
# https://github.com/immich-app/immich/blob/main/native/README.md
VIPS_TARGET_VERSION=8.19
if ! pkg-config --atleast-version="$VIPS_TARGET_VERSION" vips; then
  echo "libvips-dev $VIPS_TARGET_VERSION or higher is required, please follow README's libvips setup"
  echo "Detected version: $(pkg-config --modversion vips 2>/dev/null || echo none)"
  exit 1
fi

# Prevent Javascript OOM
export NODE_OPTIONS="--max-old-space-size=4096"

if [[ "$USER" != "immich" ]]; then
  # Disable systemd services, if installed
  (
    systemctl list-unit-files --type=service | grep "^immich" | while read i unused; do
      systemctl stop $i && \
        systemctl disable $i && \
        rm /*/systemd/system/$i &&
        systemctl daemon-reload
    done
  ) || true

  mkdir -p $IMMICH_PATH
  chown immich:immich $IMMICH_PATH

  mkdir -p /var/log/immich
  chown immich:immich /var/log/immich

  echo "Forking the script as user immich"
  sudo -u immich $0 $*

  echo "Starting systemd services"
  cp immich*.service /lib/systemd/system/
  systemctl daemon-reload
  for i in immich*.service; do
    systemctl enable $i
    systemctl start $i
  done
  exit 0
fi

# Sanity check, users should have VectorChord enabled
if psql -U immich -c "SELECT 1;" > /dev/null 2>&1; then
  # Immich is installed, check VectorChord
  if ! psql -U immich -c "SELECT * FROM pg_extension;" | grep "vchord" > /dev/null 2>&1; then
    echo "VectorChord is not enabled for Immich."
    echo "Please read https://github.com/immich-app/immich/blob/main/docs/docs/administration/postgres-standalone.md"
    exit 1
  fi
fi
if [ -e "$IMMICH_PATH/env" ]; then
  if grep -q DB_VECTOR_EXTENSION "$IMMICH_PATH/env"; then
    echo "Please remove DB_VECTOR_EXTENSION from your env file"
    exit 1
  fi
fi

BASEDIR=$(dirname "$0")
umask 077

rm -rf $APP $APP/../i18n
mkdir -p $APP

# Wipe pnpm, uv, etc
# This expects immich user's home directory to be on $IMMICH_PATH/home
rm -rf $IMMICH_PATH/home
mkdir -p $IMMICH_PATH/home
mkdir -p $IMMICH_PATH/home/.local/bin
echo 'umask 077' > $IMMICH_PATH/home/.bashrc
export PATH="$HOME/.local/bin:$PATH"

TMP=/tmp/immich-$(uuidgen)
SERVER_PRUNED=/tmp/immich-server-pruned-$(uuidgen)
# pnpm leaves its store at /tmp/.pnpm-store if /tmp is a separate filesystem
export pnpm_config_store_dir=/tmp/immich-pnpm-store-$(uuidgen)
if [[ $REV =~ ^[0-9A-Fa-f]+$ ]]; then
  # REV is a full commit hash, full clone is required
  git clone https://github.com/immich-app/immich $TMP
else
  git clone https://github.com/immich-app/immich $TMP --depth=1 -b $REV
fi
cd $TMP
git reset --hard $REV
rm -rf .git

# Replace /usr/src
grep -Rl /usr/src | xargs -n1 sed -i -e "s@/usr/src@$IMMICH_PATH@g"
mkdir -p $IMMICH_PATH/cache
grep -RlE "\"/build\"|'/build'" | xargs -n1 sed -i -e "s@\"/build\"@\"$APP\"@g" -e "s@'/build'@'$APP'@g"

# Setup pnpm
corepack use "$(node -p 'require("./package.json").packageManager')"

# Install extism/js-pdk for extism-js
curl -O https://raw.githubusercontent.com/extism/js-pdk/main/install.sh
sed -i \
  -e 's@sudo@@g' \
  -e "s@/usr/local/binaryen@$HOME/binaryen@g" \
  -e "s@/usr/local/bin@$HOME/.local/bin@g" \
    install.sh
./install.sh
rm install.sh

# Install Rust for @immich/native-core, pinned to the version used by Immich
RUST_VERSION="$(sed -n 's/^channel = "\(.*\)"$/\1/p' native/crates/native_core_ffi/rust-toolchain.toml)"
curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- \
  -y \
  --no-modify-path \
  --profile minimal \
  --default-toolchain "$RUST_VERSION"
export PATH="$HOME/.cargo/bin:$PATH"

# immich-server, web, and core plugin
# sharp is only used while building web, use its prebuilt binary
SHARP_IGNORE_GLOBAL_LIBVIPS=true pnpm \
  --filter @immich/native-core \
  --filter @immich/sdk \
  --filter @immich/plugin-sdk \
  --filter @immich/plugin-core \
  --filter immich \
  --filter immich-web \
  install --frozen-lockfile --force

pnpm --filter @immich/native-core build
pnpm --filter @immich/sdk --filter @immich/plugin-sdk --filter immich build
pnpm --filter @immich/sdk --filter immich-web build
pnpm --filter @immich/sdk --filter @immich/plugin-sdk --filter @immich/plugin-core build
pnpm --filter immich --prod --no-optional deploy "$SERVER_PRUNED"

cp -a "$SERVER_PRUNED/." $APP/
cp -a web/build $APP/www
mkdir -p $APP/plugins/immich-plugin-core
cp -a packages/plugin-core/dist $APP/plugins/immich-plugin-core/
cp -a packages/plugin-core/manifest.json $APP/plugins/immich-plugin-core/
cp -a pnpm-lock.yaml $APP/
cp -a LICENSE $APP/
cp -a i18n $APP/../

# immich-machine-learning
mkdir -p $APP/machine-learning
python3 -m venv $APP/machine-learning/venv
(
  # Initiate subshell to setup venv
  . $APP/machine-learning/venv/bin/activate
  pip3 install uv
  cd machine-learning
  # uv will download its own CPython runtime
  uv sync \
    --frozen \
    --extra cpu \
    --no-dev \
    --no-editable \
    --no-install-project \
    --no-install-workspace \
    --compile-bytecode \
    --no-progress \
    --no-cache \
    --active \
    --link-mode=copy
  cd ..
)
cp -a \
  machine-learning/immich_ml \
    $APP/machine-learning/

# Install GeoNames
mkdir -p $APP/geodata
cd $APP/geodata
# Download in parallel, xargs fails if any of them fails
xargs -n1 -P5 wget -nv <<EOF
https://download.geonames.org/export/dump/admin1CodesASCII.txt
https://download.geonames.org/export/dump/admin2Codes.txt
https://download.geonames.org/export/dump/countryInfo.txt
https://download.geonames.org/export/dump/cities500.zip
https://raw.githubusercontent.com/nvkelso/natural-earth-vector/v5.1.2/geojson/ne_10m_admin_0_countries.geojson
EOF
unzip cities500.zip
date --iso-8601=seconds | tr -d "\n" > geodata-date.txt
rm cities500.zip

# Setup upload directory
mkdir -p $IMMICH_PATH/upload
ln -s $IMMICH_PATH/upload $APP/
ln -s $IMMICH_PATH/upload $APP/machine-learning/

# Custom start.sh script
cat <<EOF > $APP/start.sh
#!/bin/bash

export PATH=/usr/lib/jellyfin-ffmpeg:$HOME/.local/bin:$PATH

set -a
. $IMMICH_PATH/env

# Match libuv's thread pool size to CPU cores like the official Docker image
: "\${CPU_CORES:=\$(nproc)}"
if [ "\$CPU_CORES" -gt 4 ]; then
  : "\${UV_THREADPOOL_SIZE:=\$CPU_CORES}"
fi
set +a

cd $APP
exec node $APP/dist/main "\$@"
EOF

chmod 700 $APP/start.sh

cat <<EOF > $APP/machine-learning/start.sh
#!/bin/bash

export PATH=/usr/lib/jellyfin-ffmpeg:$HOME/.local/bin:$PATH

set -a
. $IMMICH_PATH/env
set +a

cd $APP/machine-learning
. venv/bin/activate

set -a

: "\${MACHINE_LEARNING_HOST:=127.0.0.1}"
: "\${MACHINE_LEARNING_PORT:=3003}"
: "\${MACHINE_LEARNING_WORKERS:=1}"
: "\${MACHINE_LEARNING_HTTP_KEEPALIVE_TIMEOUT_S:=2}"
: "\${MACHINE_LEARNING_WORKER_TIMEOUT:=300}"
: "\${MACHINE_LEARNING_CACHE_FOLDER:=$IMMICH_PATH/cache}"
: "\${TRANSFORMERS_CACHE:=$IMMICH_PATH/cache}"
: "\${HF_HOME:=$IMMICH_PATH/cache/hf-cache}"
: "\${MACHINE_LEARNING_MODEL_ARENA:=false}"

exec gunicorn immich_ml.main:app \\
	-k immich_ml.config.CustomUvicornWorker \\
	-c immich_ml/gunicorn_conf.py \\
	-b "\$MACHINE_LEARNING_HOST":"\$MACHINE_LEARNING_PORT" \\
	-w "\$MACHINE_LEARNING_WORKERS" \\
	-t "\$MACHINE_LEARNING_WORKER_TIMEOUT" \\
	--keep-alive "\$MACHINE_LEARNING_HTTP_KEEPALIVE_TIMEOUT_S" \\
	--graceful-timeout 10 \\
	--no-control-socket
EOF
chmod 700 $APP/machine-learning/start.sh

# Migrate env file
if [ -e "$IMMICH_PATH/env" ]; then
  if grep -q "^MACHINE_LEARNING_HOST=" "$IMMICH_PATH/env"; then
    # Simply change MACHINE_LEARNING_HOST to IMMICH_HOST
    sed -i -e 's/MACHINE_LEARNING_HOST/IMMICH_HOST/g' "$IMMICH_PATH/env"
  fi
  if grep -q "^IMMICH_MACHINE_LEARNING_URL=" "$IMMICH_PATH/env"; then
    # Deprecated since Immich v4
    sed -i -e 's/^IMMICH_MACHINE_LEARNING_URL=/IMMICH_CONFIG_MACHINE_LEARNING_URLS=/' "$IMMICH_PATH/env"
  fi
fi

# Cleanup
rm -rf \
  $TMP \
  $SERVER_PRUNED \
  $pnpm_config_store_dir \
  $IMMICH_PATH/home/.wget-hsts \
  $IMMICH_PATH/home/.pnpm \
  $IMMICH_PATH/home/.local/share/pnpm \
  $IMMICH_PATH/home/.cargo \
  $IMMICH_PATH/home/.rustup \
  $IMMICH_PATH/home/.cache

echo
echo "Done."
echo
