#!/bin/sh
# Remove everything setup.sh created, so it can run again from scratch.
set -eu
cd "$(dirname "$0")"
HA_IMAGE=$(docker compose config --images | grep home-assistant)
docker compose down -v
# HA runs as root, so some of its files in ha-config belong to root.
docker run --rm -v "$PWD:/demo" --entrypoint rm "$HA_IMAGE" -rf /demo/ha-config
rm -rf .env certs src
