#!/usr/bin/env bash
set -euo pipefail

cd -- "$(dirname -- "${BASH_SOURCE[0]}")"
[[ $EUID -ne 0 ]] || { echo 'Run this script as the EC2 login user.' >&2; exit 1; }
[[ -f package-lock.json ]] || { echo 'Run this script from the repository.' >&2; exit 1; }
source /etc/os-release
[[ $ID == ubuntu ]] || { echo 'This script requires Ubuntu.' >&2; exit 1; }

sudo -n true
# Drop any NodeSource source (image or earlier run); a different Signed-By path breaks apt.
{ sudo grep -rlZ deb.nodesource.com /etc/apt/sources.list.d || true; } | xargs -0 -r sudo rm -f
sudo apt-get update
sudo env DEBIAN_FRONTEND=noninteractive apt-get upgrade -y
sudo apt-get install -y ca-certificates cowsay curl git gnupg nginx openssl postgresql-client rsync

download_dir=$(mktemp -d)
trap 'rm -rf -- "$download_dir"' EXIT

curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key -o "$download_dir/nodesource.asc"
gpg --batch --dearmor -o "$download_dir/nodesource.gpg" "$download_dir/nodesource.asc"
sudo install -D -m 0644 "$download_dir/nodesource.gpg" /etc/apt/keyrings/nodesource.gpg
printf '%s\n' 'deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_24.x nodistro main' \
  | sudo tee /etc/apt/sources.list.d/pokedex-nodejs.list >/dev/null
sudo apt-get update
sudo apt-get install -y nodejs
[[ $(/usr/bin/node --version) == v24.* ]] || { echo 'The workshop requires Node.js 24.' >&2; exit 1; }

curl -fsSL https://truststore.pki.rds.amazonaws.com/ap-southeast-1/ap-southeast-1-bundle.pem \
  -o "$download_dir/rds-ca.pem"
openssl x509 -in "$download_dir/rds-ca.pem" -noout
sudo install -d /etc/pokedex
sudo install -m 0644 "$download_dir/rds-ca.pem" /etc/pokedex/rds-ca.pem

# Give the frontend build swap space on a t3.micro.
if awk '/^MemTotal:/ { exit ($2 < 1500000 ? 0 : 1) }' /proc/meminfo \
  && [[ -z $(swapon --noheadings --show=NAME) ]]; then
  swap_file=/var/swap-pokedex
  if [[ ! -e $swap_file ]]; then
    sudo install -m 0600 /dev/null "$swap_file"
    sudo fallocate -l 2G "$swap_file"
    sudo mkswap "$swap_file" >/dev/null
  fi
  sudo swapon "$swap_file"
fi

export PATH="/usr/bin:$PATH"
npm ci --include=dev
echo 'EC2 setup complete. Run ./setup_connection.sh next.'
