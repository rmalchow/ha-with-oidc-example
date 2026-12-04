#!/bin/sh
# Sign in to Home Assistant through the IdP from the command line, doing what the browser does.
#
#   ./try-login.sh alice      # admin
#   ./try-login.sh bob        # normal user
#   ./try-login.sh carol      # refused by HA: her IdP group is not mapped
set -eu
cd "$(dirname "$0")"
. ./.env
user=${1:?usage: $0 <alice|bob|carol>}
HA=https://ha.localhost
IDP=https://auth.localhost

JAR=$(mktemp)
trap 'rm -f "$JAR"' EXIT
c() { curl -sS --cacert certs/ca.pem -b "$JAR" -c "$JAR" "$@"; }
location() { c -o /dev/null -w '%{redirect_url}' "$@"; }

# 1. The login page starts a login flow for the "picoidp" provider. HA answers with an
#    external step: a URL to send the browser to.
step=$(c -H 'Content-Type: application/json' "$HA/auth/login_flow" \
	-d "{\"client_id\": \"$HA/\", \"handler\": [\"oidc\", \"picoidp\"], \"redirect_uri\": \"$HA/?auth_callback=1\"}")
echo "login flow: $(echo "$step" | jq -c '{type, url}')"

# 2. The browser opens it, adding what only the page knows. HA sets a cookie and redirects to
#    the IdP.
to_idp=$(location "$HA$(echo "$step" | jq -r .url)&client_id=$HA/&state=demo")
echo "to IdP:     ${to_idp%%\?*}"

# 3. Sign in at the IdP with the form on its login page.
return=$(c -L "$to_idp" | grep -o 'name="return" value="[^"]*"' | head -1 |
	sed 's/.*value="//; s/"$//; s/&amp;/\&/g; s/&#43;/+/g')
back=$(location --data-urlencode "return=$return" --data-urlencode "login=$user" \
	--data-urlencode "password=$DEMO_PASSWORD" "$IDP/login")
while case $back in "$IDP"/*) true ;; *) false ;; esac; do back=$(location "$back"); done
echo "back to HA: ${back%%\?*}"

# 4. HA's callback checks the answer. It redirects to the app with a code, or shows an error.
result=$(c -w '\n%{http_code} %{redirect_url}' "$back")
case $(echo "$result" | tail -1) in
302*) ;;
*) echo "refused:    $(echo "$result" | sed -n 's/.*<p>\([^<]*\)<\/p>.*/\1/p' | head -1)"; exit 1 ;;
esac
code=$(echo "$result" | tail -1 | sed 's/.*[?&]code=\([^&]*\).*/\1/')

# 5. The app trades the code for tokens, as with any HA login.
access=$(c "$HA/auth/token" -d grant_type=authorization_code -d "client_id=$HA/" -d "code=$code" |
	jq -r .access_token)
# The error log is admin-only, which tells us which group the user landed in.
admin=$(c -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $access" "$HA/api/error_log")
[ "$admin" = 200 ] && role=admin || role="normal user"
echo "signed in:  $user, $role"
