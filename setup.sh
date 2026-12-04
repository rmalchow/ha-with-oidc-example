#!/bin/sh
# Set up Home Assistant with OpenID Connect login against a local identity provider (PicoIDP).
#
#   ./setup.sh
#
# Run it once, from a clean checkout. Needs docker (with compose), git, curl, jq and openssl;
# mkcert is used when installed. Takes ~10 minutes, most of it building the HA frontend.
# To start over: ./reset.sh
set -eu
cd "$(dirname "$0")"

CORE_REPO=https://github.com/rmalchow/core.git
CORE_BRANCH=oidc-login
FRONTEND_REPO=https://github.com/rmalchow/frontend.git
FRONTEND_BRANCH=oidc-external-step

HA=https://ha.localhost
IDP=https://auth.localhost
MAIL=https://mail.localhost

step() { printf '\n==> %s\n' "$*"; }

# curl that trusts our local CA and keeps a cookie jar (we sign in to the IdP's admin API).
JAR=$(mktemp)
trap 'rm -f "$JAR"' EXIT
c() { curl -sS --fail-with-body --cacert certs/ca.pem -b "$JAR" -c "$JAR" "$@"; }

wait_for() {
	printf 'waiting for %s ' "$1"
	until curl -sf -o /dev/null --cacert certs/ca.pem "$1"; do printf .; sleep 2; done
	echo " up"
}

for tool in docker git curl jq openssl; do
	command -v "$tool" >/dev/null || { echo "Missing: $tool"; exit 1; }
done
[ ! -e .env ] || { echo ".env exists: this was set up already; run ./reset.sh to start over"; exit 1; }

step "1. Secrets"
# The IdP's two keys, and one password for every demo user (IdP and HA alike).
umask 077
cat > .env <<EOF
IDP_PASSWORD_PEPPER=$(openssl rand -base64 32)
IDP_KEY_ENCRYPTION_KEY=$(openssl rand -base64 32)
DEMO_PASSWORD=$(openssl rand -base64 12 | tr -d '/+=')
EOF
umask 022
. ./.env

step "2. Certificates for ha.localhost, auth.localhost, mail.localhost"
mkdir -p certs
if command -v mkcert >/dev/null; then
	# mkcert's CA is trusted by your browsers after `mkcert -install`.
	mkcert -install
	cp "$(mkcert -CAROOT)/rootCA.pem" certs/ca.pem
	mkcert -cert-file certs/localhost.pem -key-file certs/localhost-key.pem \
		ha.localhost auth.localhost mail.localhost
else
	# A throwaway CA. Import certs/ca.pem into your browser, or accept the warnings.
	# Python checks certificates strictly, hence the extensions.
	openssl req -x509 -newkey rsa:2048 -nodes -days 365 -subj "/CN=ha-with-oidc demo CA" \
		-addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign \
		-keyout certs/ca-key.pem -out certs/ca.pem 2>/dev/null
	openssl req -newkey rsa:2048 -nodes -subj "/CN=ha.localhost" \
		-keyout certs/localhost-key.pem -out certs/localhost.csr 2>/dev/null
	cat > certs/san.ext <<-'EXT'
	subjectAltName=DNS:ha.localhost,DNS:auth.localhost,DNS:mail.localhost
	basicConstraints=CA:FALSE
	keyUsage=critical,digitalSignature,keyEncipherment
	extendedKeyUsage=serverAuth
	authorityKeyIdentifier=keyid,issuer
	EXT
	openssl x509 -req -in certs/localhost.csr -CA certs/ca.pem -CAkey certs/ca-key.pem \
		-CAcreateserial -days 365 -extfile certs/san.ext -out certs/localhost.pem 2>/dev/null
	rm certs/localhost.csr certs/san.ext
fi
chmod 644 certs/localhost-key.pem
# HA trusts the public CAs from its own image plus ours (REQUESTS_CA_BUNDLE in compose).
HA_IMAGE=$(docker compose config --images | grep home-assistant)
docker run --rm --entrypoint python3 "$HA_IMAGE" \
	-c 'import certifi; print(open(certifi.where()).read())' > certs/bundle.pem
cat certs/ca.pem >> certs/bundle.pem

step "3. Source code: the core and frontend branches"
mkdir -p src
# Only homeassistant/ of core is needed; it is mounted over the code in the HA image.
git clone --quiet --depth 1 --branch "$CORE_BRANCH" --filter=blob:none --sparse "$CORE_REPO" src/core
git -C src/core sparse-checkout set homeassistant
# The translation files are generated, not in git. The branch changes no strings, so take them
# from the image.
docker run --rm --entrypoint sh "$HA_IMAGE" -c \
	'cd /usr/src/homeassistant/homeassistant && find . -path "*/translations/*" | tar cf - -T -' |
	tar xf - -C src/core/homeassistant
git clone --quiet --depth 1 --branch "$FRONTEND_BRANCH" "$FRONTEND_REPO" src/frontend
echo "building the frontend (several minutes)"
docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp -e COREPACK_ENABLE_DOWNLOAD_PROMPT=0 \
	-e COREPACK_HOME=/tmp/corepack -v "$PWD/src/frontend:/src" -w /src node:24 \
	sh -c 'mkdir -p /tmp/bin && corepack enable --install-directory /tmp/bin && PATH=/tmp/bin:$PATH && script/bootstrap && script/build_frontend' \
	> src/frontend-build.log 2>&1 || { echo "frontend build failed, see src/frontend-build.log"; exit 1; }

step "4. Start the identity provider"
docker compose up -d traefik idp mailpit
wait_for "$IDP/readyz"
wait_for "$MAIL/"

step "5. Configure the identity provider"
# The bootstrap admin gets a set-password mail; read it from mailpit and set DEMO_PASSWORD.
set_password() {
	email=$1
	id=$(c "$MAIL/api/v1/search?query=to:$email&limit=1" | jq -r '.messages[0].ID')
	token=$(c "$MAIL/api/v1/message/$id" | jq -r .Text | grep -o 'token=[A-Za-z0-9_-]*' | head -1 | cut -d= -f2)
	c -o /dev/null --data-urlencode "token=$token" --data-urlencode "new=$DEMO_PASSWORD" \
		--data-urlencode "repeat=$DEMO_PASSWORD" "$IDP/password/reset"
}
api() { method=$1 path=$2; shift 2; c -X "$method" -H 'Content-Type: application/json' "$IDP/api$path" "$@"; }

sleep 2 # the admin mail is sent right after start
set_password admin@example.com
c -o /dev/null --data-urlencode login=admin --data-urlencode "password=$DEMO_PASSWORD" "$IDP/login"
root=$(api GET /session | jq -r '.roots[0].id')

# The client HA signs in with. "send_groups" puts the groups claim into the tokens.
client=$(api POST "/folders/$root/clients" -d '{
	"client_id": "ha", "display_name": "Home Assistant", "confidential": true,
	"redirect_uris": ["https://ha.localhost/auth/oidc/callback"],
	"send_groups": true, "grant_types": ["authorization_code"]}')
client_db_id=$(echo "$client" | jq -r .id)
client_secret=$(echo "$client" | jq -r .secret)

# Three groups may sign in to the client; HA maps two of them (see ha-config below).
for group in ha-admins ha-users ha-guests; do
	group_id=$(api POST "/folders/$root/groups" -d "{\"name\": \"$group\"}" | jq -r .id)
	api POST "/clients/$client_db_id/principals" -d "{\"principal_id\": \"$group_id\"}" >/dev/null
	eval "group_$(echo "$group" | tr - _)=$group_id"
done

# alice is an admin in HA, bob a normal user, carol is let in by the IdP but refused by HA.
for user in alice:ha-admins bob:ha-users carol:ha-guests; do
	name=${user%%:*} group=${user#*:}
	user_id=$(api POST "/folders/$root/users" \
		-d "{\"username\": \"$name\", \"email\": \"$name@example.com\", \"display_name\": \"$name\"}" | jq -r .id)
	eval "group_id=\$group_$(echo "$group" | tr - _)"
	api POST "/groups/$group_id/members" -d "{\"member_id\": \"$user_id\"}" >/dev/null
	api POST "/users/$user_id/password-reset" >/dev/null
	sleep 1
	set_password "$name@example.com"
	echo "IdP user $name in $group"
done

step "6. Configure Home Assistant"
mkdir -p ha-config/.storage
printf 'oidc_client_secret: "%s"\n' "$client_secret" > ha-config/secrets.yaml
cat > ha-config/configuration.yaml <<'EOF'
default_config:

# The login page with the external-step change.
frontend:
  development_repo: /frontend

auth:
  oidc:
    picoidp:
      name: PicoIDP
      client_id: ha
      client_secret: !secret oidc_client_secret
      metadata_url: https://auth.localhost/.well-known/openid-configuration
      scope: openid profile email groups
      autoprovision: true
      group_mapping:
        ha-admins: system-admin
        ha-users: system-users
      max_session_age: "24:00:00"
EOF
# HA sits behind Traefik, so it must trust the proxy's X-Forwarded-* headers. HA moves http:
# settings from YAML into this file once, as a trial that an admin must confirm in the UI within
# 5 minutes, so we write the stored settings directly instead.
cat > ha-config/.storage/http <<'EOF'
{"version": 3, "minor_version": 2, "key": "http", "data": {
  "stable": {"server_port": 8123, "use_x_forwarded_for": true,
             "trusted_proxies": ["172.16.0.0/12", "192.168.0.0/16", "10.0.0.0/8"],
             "cors_allowed_origins": ["https://cast.home-assistant.io"],
             "login_attempts_threshold": -1, "ip_ban_enabled": true,
             "ssl_profile": "intermediate_v6", "use_x_frame_options": true,
             "ssl_peer_certificate_remote": false,
             "created_at": "2026-12-04T00:00:00+00:00", "error": null, "error_message": null},
  "pending": null, "yaml_migration_done": true}}
EOF

step "7. Start Home Assistant and create its owner"
docker compose up -d homeassistant
wait_for "$HA/manifest.json"
# The owner is a normal local account, so you can still sign in if the IdP is down.
jq -n --arg password "$DEMO_PASSWORD" \
	'{client_id: "https://ha.localhost/", name: "Owner", username: "owner", password: $password, language: "en"}' |
	c -o /dev/null -H 'Content-Type: application/json' -d @- "$HA/api/onboarding/users"

cat <<EOF

Done.

  Home Assistant  $HA            (finish the setup wizard as "owner" first)
  IdP             $IDP
  Mail            $MAIL

  Password for every account (owner, alice, bob, carol, admin): $DEMO_PASSWORD
  It is also in .env as DEMO_PASSWORD.

Then log out, pick "PicoIDP" on the login page and sign in as alice, bob or carol.
EOF
